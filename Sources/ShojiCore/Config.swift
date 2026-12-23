import AppKit

// MARK: - Configuration (i3 syntax)

struct ColorScheme {
    var border: NSColor
    var background: NSColor
    var text: NSColor

    /// nil if a color isn't `#rrggbb` or `#rrggbbaa`.
    init?(border: String, background: String, text: String) {
        guard let border = NSColor.fromHex(border), let background = NSColor.fromHex(background),
              let text = NSColor.fromHex(text) else { return nil }
        (self.border, self.background, self.text) = (border, background, text)
    }
}

/// Criteria of a `for_window [app="FaceTime"] floating enable` line.
struct WindowRule {
    var app: String?
    var title: String?

    func matches(app appName: String, title windowTitle: String) -> Bool {
        if let app, app.caseInsensitiveCompare(appName) != .orderedSame { return false }
        if let title, !windowTitle.localizedCaseInsensitiveContains(title) { return false }
        return app != nil || title != nil
    }
}

struct Config {
    var bindings: [KeyCombo: Command] = [:]
    var startupCommands: [String] = []
    /// Windows matching any of these rules start floating.
    var floatingRules: [WindowRule] = []
    /// `workspace <name> output <display>...` lines, in config order.
    var workspaceOutputs: [(workspace: String, outputs: [String])] = []

    var gapsInner: CGFloat = 0
    var gapsOuter: CGFloat = 0
    var titleHeight: CGFloat = 22
    var fontName: String?
    var fontSize: CGFloat = 12
    var defaultLayout: LayoutKind = .splitH
    var workspaceAutoBackAndForth = false
    /// Title bars on split windows too (i3 `default_border normal`).
    var drawLeafTitleBars = false
    /// Bar title template; {title}/{app} (or %title/%app) are substituted.
    var titleFormat = "{title} - {app}"
    /// How long a tiled window takes to move to a new frame. 0 moves it
    /// at once.
    var animationDuration: TimeInterval = 0

    // i3 default colors.
    var clientFocused = ColorScheme(border: "#4c7899", background: "#285577", text: "#ffffff")!
    var clientFocusedInactive = ColorScheme(border: "#333333", background: "#5f676a", text: "#ffffff")!
    var clientUnfocused = ColorScheme(border: "#333333", background: "#222222", text: "#888888")!

    var font: NSFont {
        if let name = fontName, let f = NSFont(name: name, size: fontSize) { return f }
        return NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }

    static var defaultPath: String {
        let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
            ?? (NSHomeDirectory() + "/.config")
        return xdg + "/shoji/config"
    }
}

// MARK: - Parser

struct ConfigParser {
    private(set) var warnings: [String] = []
    private var variables: [String: String] = [:]

    mutating func parse(contents: String) -> Config {
        var config = Config()
        // Open braces of a `mode` or `bar` block being skipped.
        var skippedDepth = 0
        for (index, rawLine) in contents.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let lineNumber = index + 1
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let tokens = tokenize(substituteVariables(in: line))
            guard !tokens.isEmpty else { continue }
            if skippedDepth > 0 {
                if tokens.last == "{" { skippedDepth += 1 }
                if tokens[0] == "}" { skippedDepth -= 1 }
                continue
            }
            // A binding in a mode only applies in that mode, so it must not
            // become a global one.
            if ["mode", "bar"].contains(tokens[0]), tokens.last == "{" {
                warn(lineNumber, "ignoring unsupported block '\(tokens[0])'")
                skippedDepth = 1
                continue
            }
            parseDirective(tokens, line: lineNumber, into: &config)
        }
        return config
    }

    mutating func parseFile(at path: String) -> Config {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            warnings.append("could not read config at \(path); using built-in defaults")
            return defaultConfig()
        }
        return parse(contents: contents)
    }

    /// Longest name first, so $mod doesn't replace the start of $mod1.
    private func substituteVariables(in line: String) -> String {
        var result = line
        for (name, value) in variables.sorted(by: { $0.key.count > $1.key.count }) {
            result = result.replacingOccurrences(of: name, with: value)
        }
        return result
    }

    private mutating func warn(_ line: Int, _ message: String) {
        warnings.append("config line \(line): \(message)")
    }

    private mutating func parseDirective(_ tokens: [String], line: Int, into config: inout Config) {
        switch tokens[0] {
        case "set":
            guard tokens.count >= 3, tokens[1].hasPrefix("$") else {
                warn(line, "set: expected 'set $name value'")
                return
            }
            variables[tokens[1]] = tokens[2...].joined(separator: " ")

        case "bindsym", "bindcode":
            let args = tokens.dropFirst().drop { $0.hasPrefix("--") }
            guard let spec = args.first, args.count >= 2 else {
                warn(line, "bindsym: expected 'bindsym <combo> <command>'")
                return
            }
            do {
                let combo = try parseKeyCombo(spec)
                let command = try parseCommand(Array(args.dropFirst()))
                if config.bindings[combo] != nil {
                    warn(line, "bindsym \(spec): duplicate binding, overriding")
                }
                config.bindings[combo] = command
            } catch {
                warn(line, "bindsym \(spec): \(error)")
            }

        case "exec", "exec_always":
            config.startupCommands.append(parseShellCommand(tokens.dropFirst()))

        case "gaps":
            guard tokens.count >= 3, let value = Double(tokens[2]) else {
                warn(line, "gaps: expected 'gaps inner|outer <px>'")
                return
            }
            switch tokens[1] {
            case "inner": config.gapsInner = CGFloat(value)
            case "outer": config.gapsOuter = CGFloat(value)
            default: warn(line, "gaps: unknown kind '\(tokens[1])'")
            }

        case "font":
            // i3: "font pango:DejaVu Sans Mono 10"
            var args = Array(tokens.dropFirst())
            if let last = args.last, let size = Double(last) {
                config.fontSize = CGFloat(size)
                args.removeLast()
            }
            var name = args.joined(separator: " ")
            if name.hasPrefix("pango:") { name.removeFirst("pango:".count) }
            if !name.isEmpty && name.lowercased() != "monospace" { config.fontName = name }

        case "client.focused", "client.focused_inactive", "client.unfocused", "client.urgent":
            // client.<class> <border> <background> <text> [indicator] [child_border]
            guard tokens.count >= 4,
                  let scheme = ColorScheme(border: tokens[1], background: tokens[2], text: tokens[3]) else {
                warn(line, "\(tokens[0]): expected three #rrggbb colors")
                return
            }
            switch tokens[0] {
            case "client.focused": config.clientFocused = scheme
            case "client.focused_inactive": config.clientFocusedInactive = scheme
            case "client.unfocused": config.clientUnfocused = scheme
            // client.urgent is unused; macOS doesn't have an urgency hint.
            default: break
            }

        case "workspace_layout":
            guard tokens.count >= 2 else { return }
            switch tokens[1] {
            case "tabbed": config.defaultLayout = .tabbed
            case "stacking", "stacked": config.defaultLayout = .stacked
            case "default": config.defaultLayout = .splitH
            default: warn(line, "workspace_layout: unknown '\(tokens[1])'")
            }

        case "workspace":
            guard tokens.count >= 4, tokens[2] == "output" else {
                warn(line, "workspace: expected 'workspace <name> output <display>...'")
                return
            }
            if let index = config.workspaceOutputs.firstIndex(where: { $0.workspace == tokens[1] }) {
                warn(line, "workspace \(tokens[1]) is already assigned; this line replaces it")
                config.workspaceOutputs.remove(at: index)
            }
            config.workspaceOutputs.append((tokens[1], Array(tokens[3...])))

        case "workspace_auto_back_and_forth":
            config.workspaceAutoBackAndForth = (tokens.count >= 2 && tokens[1] == "yes")

        case "title_format":
            guard tokens.count >= 2 else {
                warn(line, "title_format: expected a format string")
                return
            }
            config.titleFormat = tokens[1...].joined(separator: " ")

        case "title_height":
            // shoji extension: title bar height in points.
            if tokens.count >= 2, let value = Double(tokens[1]) {
                config.titleHeight = CGFloat(value)
            } else {
                warn(line, "title_height: expected a number")
            }

        case "animation_duration":
            // shoji extension: milliseconds; 0 turns animation off.
            if tokens.count >= 2, let value = Int(tokens[1]), value >= 0 {
                config.animationDuration = TimeInterval(value) / 1000
            } else {
                warn(line, "animation_duration: expected milliseconds")
            }

        case "default_border", "new_window":
            guard tokens.count >= 2 else { return }
            config.drawLeafTitleBars = (tokens[1] == "normal")

        case "for_window":
            if let rule = parseWindowRule(tokens, line: line) { config.floatingRules.append(rule) }

        case "floating_modifier", "default_floating_border",
             "hide_edge_borders", "focus_follows_mouse", "bar", "mode", "}",
             "assign", "smart_gaps", "smart_borders":
            warn(line, "ignoring unsupported directive '\(tokens[0])'")

        default:
            warn(line, "unknown directive '\(tokens[0])'")
        }
    }

    /// `for_window [<criteria>] floating enable`; nil, with a warning, for
    /// anything else.
    private mutating func parseWindowRule(_ tokens: [String], line: Int) -> WindowRule? {
        let args = Array(tokens.dropFirst())
        guard let open = args.firstIndex(where: { $0.hasPrefix("[") }),
              let close = args[open...].firstIndex(where: { $0.hasSuffix("]") }) else {
            warn(line, "for_window: expected criteria like [app=\"FaceTime\"]")
            return nil
        }
        var inner = args[open...close].joined(separator: " ")
        inner.removeFirst()
        inner.removeLast()
        // The tokenizer strips quotes, so a piece without "=" is the
        // rest of a value with spaces ("Google Chrome").
        var pairs: [(key: String, value: String)] = []
        for piece in inner.split(separator: " ").map(String.init) {
            if let eq = piece.firstIndex(of: "="),
               piece[..<eq].allSatisfy({ $0.isLetter || $0 == "_" }) {
                pairs.append((String(piece[..<eq]), String(piece[piece.index(after: eq)...])))
            } else if !pairs.isEmpty {
                pairs[pairs.count - 1].value += " " + piece
            }
        }
        var rule = WindowRule()
        for (key, value) in pairs {
            switch key {
            case "app", "class", "instance": rule.app = value
            case "title": rule.title = value
            default: warn(line, "for_window: ignoring criterion '\(key)'")
            }
        }
        guard rule.app != nil || rule.title != nil else {
            warn(line, "for_window: no usable criteria (requires app= or title=)")
            return nil
        }
        let action = args[(close + 1)...].joined(separator: " ")
        guard action == "floating enable" else {
            warn(line, "for_window: only 'floating enable' is supported, got '\(action)'")
            return nil
        }
        return rule
    }

    /// The config shoji uses when there's no file: the built-in bindings.
    mutating func defaultConfig() -> Config {
        parse(contents: """
        set $mod Mod1
        bindsym $mod+Return exec open -a Terminal
        bindsym $mod+q kill
        bindsym $mod+h focus left
        bindsym $mod+j focus down
        bindsym $mod+k focus up
        bindsym $mod+l focus right
        bindsym $mod+Shift+h move left
        bindsym $mod+Shift+j move down
        bindsym $mod+Shift+k move up
        bindsym $mod+Shift+l move right
        bindsym $mod+Ctrl+h resize shrink width 10 px or 10 ppt
        bindsym $mod+Ctrl+j resize grow height 10 px or 10 ppt
        bindsym $mod+Ctrl+k resize shrink height 10 px or 10 ppt
        bindsym $mod+Ctrl+l resize grow width 10 px or 10 ppt
        bindsym $mod+b split h
        bindsym $mod+v split v
        bindsym $mod+w layout tabbed
        bindsym $mod+s layout stacking
        bindsym $mod+e layout toggle split
        bindsym $mod+f fullscreen toggle
        bindsym $mod+Shift+space floating toggle
        bindsym $mod+space focus mode_toggle
        bindsym $mod+n rename
        bindsym $mod+1 workspace number 1
        bindsym $mod+2 workspace number 2
        bindsym $mod+3 workspace number 3
        bindsym $mod+4 workspace number 4
        bindsym $mod+5 workspace number 5
        bindsym $mod+Shift+1 move container to workspace number 1
        bindsym $mod+Shift+2 move container to workspace number 2
        bindsym $mod+Shift+3 move container to workspace number 3
        bindsym $mod+Shift+4 move container to workspace number 4
        bindsym $mod+Shift+5 move container to workspace number 5
        bindsym $mod+Tab workspace next
        bindsym $mod+Shift+Tab workspace prev
        bindsym $mod+Shift+c reload
        bindsym $mod+Shift+e exit
        """)
    }
}
