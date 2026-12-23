import Foundation

// MARK: - Commands (the right-hand side of a bindsym), i3 syntax.

enum WorkspaceTarget {
    case named(String)
    case next
    case previous
    case nextOnOutput
    case previousOnOutput
    case backAndForth
}

enum OutputTarget {
    case direction(Direction)
    case next
    case previous
    /// A display name, or i3's `current` / `primary`.
    case named(String)
}

enum SplitArg {
    case horizontal, vertical, toggle
}

enum LayoutArg {
    case tabbed, stacked, splitH, splitV, toggleSplit
}

enum ResizeDirection: String {
    case width, height, left, right, up, down

    var isHorizontal: Bool { self == .width || self == .left || self == .right }
    /// The edge that moves, or nil for `width` and `height`.
    var edge: Direction? { Direction(rawValue: rawValue) }
}

/// The unit of a `resize set` amount: points, or ppt of the split's extent
/// (of the display's usable frame for a floating window).
enum ResizeUnit: String {
    case px, ppt
}

struct ResizeAmount {
    var value: CGFloat
    var unit: ResizeUnit
}

enum ResizeArg {
    /// `resize grow|shrink`. shoji applies `px` to a floating window. To a
    /// tiled window it applies `ppt`, or if `ppt` is nil, `px` converted to a
    /// fraction of the split's extent.
    case change(ResizeDirection, grow: Bool, px: CGFloat, ppt: CGFloat?)
    /// `resize set`. nil leaves that axis unchanged.
    case set(width: ResizeAmount?, height: ResizeAmount?)
}

enum Command {
    case focus(Direction)
    case move(Direction)
    case split(SplitArg)
    case layout(LayoutArg)
    case resize(ResizeArg)
    case workspace(WorkspaceTarget)
    case moveToWorkspace(WorkspaceTarget)
    case focusOutput(OutputTarget)
    case moveToOutput(OutputTarget)
    case moveWorkspaceToOutput(OutputTarget)
    case floatingToggle
    case focusModeToggle
    case fullscreenToggle
    case exec(String)
    case kill
    case rename
    case reload
    case exit
}

extension WorkspaceTarget: CustomStringConvertible {
    var description: String {
        switch self {
        case .named(let name): return name
        case .next: return "next"
        case .previous: return "prev"
        case .nextOnOutput: return "next_on_output"
        case .previousOnOutput: return "prev_on_output"
        case .backAndForth: return "back_and_forth"
        }
    }
}

extension OutputTarget: CustomStringConvertible {
    var description: String {
        switch self {
        case .direction(let d): return d.rawValue
        case .next: return "next"
        case .previous: return "prev"
        case .named(let name): return name
        }
    }
}

extension ResizeAmount: CustomStringConvertible {
    var description: String { String(format: "%g %@", Double(value), unit.rawValue) }
}

extension ResizeArg: CustomStringConvertible {
    var description: String {
        switch self {
        case .change(let direction, let grow, let px, let ppt):
            let amount = ppt.map { String(format: " or %g ppt", Double($0)) } ?? ""
            return String(format: "%@ %@ %g px", grow ? "grow" : "shrink", direction.rawValue, Double(px))
                + amount
        case .set(let width, let height):
            let axes = [width.map { "width \($0)" }, height.map { "height \($0)" }].compactMap { $0 }
            return (["set"] + axes).joined(separator: " ")
        }
    }
}

extension Command: CustomStringConvertible {
    var description: String {
        switch self {
        case .focus(let d): return "focus \(d.rawValue)"
        case .move(let d): return "move \(d.rawValue)"
        case .split(let arg): return "split \(arg)"
        case .layout(let arg): return "layout \(arg)"
        case .resize(let arg): return "resize \(arg)"
        case .workspace(let target): return "workspace \(target)"
        case .moveToWorkspace(let target): return "move to workspace \(target)"
        case .focusOutput(let target): return "focus output \(target)"
        case .moveToOutput(let target): return "move to output \(target)"
        case .moveWorkspaceToOutput(let target): return "move workspace to output \(target)"
        case .floatingToggle: return "floating toggle"
        case .focusModeToggle: return "focus mode_toggle"
        case .fullscreenToggle: return "fullscreen toggle"
        case .exec(let cmd): return "exec \(cmd)"
        case .kill: return "kill"
        case .rename: return "rename"
        case .reload: return "reload"
        case .exit: return "exit"
        }
    }
}

func parseCommand(_ tokens: [String]) throws -> Command {
    guard let head = tokens.first else { throw "empty command" }
    var args = tokens.dropFirst()
    @discardableResult func take(_ words: String...) -> Bool {
        guard args.starts(with: words) else { return false }
        args.removeFirst(words.count)
        return true
    }

    switch head {
    case "focus":
        guard let arg = args.first else { throw "focus: missing direction" }
        if let direction = Direction(rawValue: arg) { return .focus(direction) }
        if arg == "mode_toggle" { return .focusModeToggle }
        if take("output") { return .focusOutput(try parseOutputTarget(args)) }
        throw "focus: unsupported argument '\(arg)'"

    case "move":
        guard let arg = args.first else { throw "move: missing argument" }
        if let direction = Direction(rawValue: arg) { return .move(direction) }
        let all = args
        if take("workspace", "to", "output") { return .moveWorkspaceToOutput(try parseOutputTarget(args)) }
        if !take("container") { take("window") }
        take("to")
        if take("workspace") { return .moveToWorkspace(try parseWorkspaceTarget(args)) }
        if take("output") { return .moveToOutput(try parseOutputTarget(args)) }
        throw "move: unsupported argument '\(all.joined(separator: " "))'"

    case "split":
        guard let arg = args.first else { throw "split: missing argument" }
        switch arg {
        case "h", "horizontal": return .split(.horizontal)
        case "v", "vertical": return .split(.vertical)
        case "toggle": return .split(.toggle)
        default: throw "split: unsupported argument '\(arg)'"
        }

    case "layout":
        guard let arg = args.first else { throw "layout: missing argument" }
        switch arg {
        case "tabbed": return .layout(.tabbed)
        case "stacking", "stacked": return .layout(.stacked)
        case "splith": return .layout(.splitH)
        case "splitv": return .layout(.splitV)
        case "toggle": return .layout(.toggleSplit)
        default: throw "layout: unsupported argument '\(arg)'"
        }

    case "resize": return .resize(try parseResize(args))
    case "workspace": return .workspace(try parseWorkspaceTarget(args))
    case "floating": return .floatingToggle
    case "fullscreen": return .fullscreenToggle
    case "exec", "exec_always": return .exec(parseShellCommand(args))
    case "kill": return .kill
    case "rename": return .rename
    case "reload", "restart": return .reload
    case "exit", "quit": return .exit
    default: throw "unsupported command '\(head)'"
    }
}

/// The arguments of an `exec`, without i3's startup-notification flag.
func parseShellCommand(_ args: ArraySlice<String>) -> String {
    (args.first == "--no-startup-id" ? args.dropFirst() : args).joined(separator: " ")
}

private func parseWorkspaceTarget(_ args: ArraySlice<String>) throws -> WorkspaceTarget {
    let args = args.first == "number" ? args.dropFirst() : args
    switch args.first {
    case nil: throw "workspace: missing target"
    case "next": return .next
    case "prev": return .previous
    case "next_on_output": return .nextOnOutput
    case "prev_on_output": return .previousOnOutput
    case "back_and_forth": return .backAndForth
    default: return .named(args.joined(separator: " "))
    }
}

private func parseOutputTarget(_ args: ArraySlice<String>) throws -> OutputTarget {
    guard let first = args.first else { throw "output: missing target" }
    if let direction = Direction(rawValue: first) { return .direction(direction) }
    switch first {
    case "next": return .next
    case "prev": return .previous
    default: return .named(args.joined(separator: " "))
    }
}

private func parseResize(_ tokens: ArraySlice<String>) throws -> ResizeArg {
    var args = tokens
    @discardableResult func take(_ word: String) -> Bool {
        guard args.first == word else { return false }
        args.removeFirst()
        return true
    }
    func number(orThrow message: String) throws -> CGFloat {
        guard let token = args.first, let value = Double(token), value.isFinite, value >= 0 else { throw message }
        args.removeFirst()
        return CGFloat(value)
    }
    /// nil for 0, which leaves the axis unchanged.
    func amount(orThrow message: String) throws -> ResizeAmount? {
        let value = try number(orThrow: message)
        let unit = args.first.flatMap(ResizeUnit.init(rawValue:))
        if unit != nil { args.removeFirst() }
        return value == 0 ? nil : ResizeAmount(value: value, unit: unit ?? .px)
    }

    let arg: ResizeArg
    switch args.popFirst() {
    case let verb? where verb == "grow" || verb == "shrink":
        guard let direction = args.popFirst().flatMap(ResizeDirection.init(rawValue:)) else {
            throw "resize \(verb): expected width, height, left, right, up or down"
        }
        var px: CGFloat = 10, ppt: CGFloat? = 10
        if !args.isEmpty {
            px = try number(orThrow: "resize \(verb): expected an amount in px")
            ppt = nil
            take("px")
            if take("or") {
                ppt = try number(orThrow: "resize \(verb): expected an amount in ppt after 'or'")
                take("ppt")
            }
        }
        arg = .change(direction, grow: verb == "grow", px: px, ppt: ppt)
    case "set":
        let noHeight = "resize set: expected a height"
        var width: ResizeAmount?, height: ResizeAmount?
        if take("height") {
            height = try amount(orThrow: noHeight)
        } else {
            take("width")
            width = try amount(orThrow: "resize set: expected a width")
            if !args.isEmpty {
                take("height")
                height = try amount(orThrow: noHeight)
            }
        }
        arg = .set(width: width, height: height)
    default:
        throw "resize: expected grow, shrink or set"
    }
    guard args.isEmpty else { throw "resize: unexpected '\(args.joined(separator: " "))'" }
    return arg
}

func runShellCommand(_ command: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    do {
        try process.run()
    } catch {
        log("exec failed: \(error.localizedDescription)")
    }
}
