import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem

// MARK: - Key combos

extension CGEventFlags {
    /// macOS sets one or both of these with `maskAlternate`, for the Option keys
    /// that are down.
    static let leftAlternate = CGEventFlags(rawValue: UInt64(NX_DEVICELALTKEYMASK))
    static let rightAlternate = CGEventFlags(rawValue: UInt64(NX_DEVICERALTKEYMASK))
}

struct KeyCombo: Hashable {
    let keyCode: CGKeyCode
    /// The flags after `normalize(_:)`.
    let modifiers: UInt64

    static let relevantFlags: CGEventFlags = [
        .maskCommand, .maskAlternate, .maskControl, .maskShift, .leftAlternate, .rightAlternate,
    ]

    static func normalize(_ flags: CGEventFlags) -> UInt64 {
        flags.intersection(relevantFlags).rawValue
    }

    /// The combo that a binding for either Option key has.
    var withEitherOption: KeyCombo {
        let sides: CGEventFlags = [.leftAlternate, .rightAlternate]
        return KeyCombo(keyCode: keyCode, modifiers: modifiers & ~sides.rawValue)
    }
}

func modifierFlag(for name: String) -> CGEventFlags? {
    switch name.lowercased() {
    case "mod4", "cmd", "command", "super": return .maskCommand
    case "mod1", "alt", "option", "opt": return .maskAlternate
    case "leftalt", "leftoption", "leftopt": return [.maskAlternate, .leftAlternate]
    case "rightalt", "rightoption", "rightopt": return [.maskAlternate, .rightAlternate]
    case "control", "ctrl": return .maskControl
    case "shift": return .maskShift
    default: return nil
    }
}

/// The codes are key positions on the ANSI US layout, not characters.
let keyCodeTable: [String: Int] = [
    "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
    "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
    "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
    "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
    "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
    "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
    "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
    "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
    "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
    "8": kVK_ANSI_8, "9": kVK_ANSI_9,
    "return": kVK_Return, "enter": kVK_Return,
    "space": kVK_Space,
    "tab": kVK_Tab,
    "escape": kVK_Escape,
    "backspace": kVK_Delete,
    "delete": kVK_ForwardDelete,
    "left": kVK_LeftArrow, "right": kVK_RightArrow,
    "up": kVK_UpArrow, "down": kVK_DownArrow,
    "minus": kVK_ANSI_Minus, "equal": kVK_ANSI_Equal,
    "bracketleft": kVK_ANSI_LeftBracket, "bracketright": kVK_ANSI_RightBracket,
    "semicolon": kVK_ANSI_Semicolon, "apostrophe": kVK_ANSI_Quote, "quote": kVK_ANSI_Quote,
    "comma": kVK_ANSI_Comma, "period": kVK_ANSI_Period, "slash": kVK_ANSI_Slash,
    "backslash": kVK_ANSI_Backslash, "grave": kVK_ANSI_Grave,
    "home": kVK_Home, "end": kVK_End, "prior": kVK_PageUp, "next": kVK_PageDown,
    "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5,
    "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10,
    "f11": kVK_F11, "f12": kVK_F12,
]

/// The caller must substitute variables such as `$mod` first.
func parseKeyCombo(_ spec: String) throws -> KeyCombo {
    var flags: CGEventFlags = []
    var key: Int?
    for part in spec.split(separator: "+").map(String.init) {
        if let flag = modifierFlag(for: part) {
            flags.insert(flag)
        } else if let code = keyCodeTable[part.lowercased()] {
            if key != nil { throw "multiple keys in '\(spec)'" }
            key = code
        } else {
            throw "unknown key '\(part)' in '\(spec)'"
        }
    }
    guard let keyCode = key else { throw "no key in '\(spec)'" }
    return KeyCombo(keyCode: CGKeyCode(keyCode), modifiers: flags.rawValue)
}

// MARK: - The macOS app switcher (cmd-tab)

/// The Dock doesn't report the switcher, but shoji's tap receives the keys that
/// control it.
enum AppSwitcherPhase {
    case opened
    /// The user released cmd, or the tap was off and may have missed the
    /// release. The Dock activates the selected app.
    case committed
    /// The user pressed Escape or cmd-period. The Dock doesn't activate an app.
    case cancelled
}

// MARK: - Hotkey manager (CGEvent tap)

final class HotkeyManager {
    private var tap: CFMachPort?

    // The tap thread reads `bindings` and `suspended`; the main thread writes
    // them. `handler`, `appSwitcherHandler` and `deliver` aren't locked; set
    // them before `start()`.
    private let lock = NSLock()
    private var _bindings: [KeyCombo: Command] = [:]
    private var _suspended = false

    var bindings: [KeyCombo: Command] {
        get { lock.withLock { _bindings } }
        set { lock.withLock { _bindings = newValue } }
    }
    var suspended: Bool {
        get { lock.withLock { _suspended } }
        set { lock.withLock { _suspended = newValue } }
    }
    var handler: ((Command) -> Void)?
    var appSwitcherHandler: ((AppSwitcherPhase) -> Void)?
    /// Only the tap thread uses this.
    private var switcherOpen = false
    var deliver: (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }

    func start() -> Bool {
        // The release of cmd arrives as flagsChanged, not as a key event.
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)

        // Every keystroke on the system waits for this tap's run loop, and
        // macOS disables the tap after about a second. AX calls can block the
        // main run loop that long, so the tap gets its own thread.
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "shoji.hotkeys"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    /// `handle` only re-enables the tap when it receives a tapDisabled event.
    @discardableResult
    func reenableIfNeeded() -> Bool {
        guard let tap, !CGEvent.tapIsEnabled(tap: tap) else { return false }
        CGEvent.tapEnable(tap: tap, enable: true)
        log("event tap was disabled; re-enabled")
        return true
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let passThrough = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            debugLog("tap: disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input"), re-enabling")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            // The tap was off and can have missed the release of cmd.
            if switcherOpen { closeAppSwitcher(.committed) }
            return passThrough
        }
        if type == .flagsChanged {
            if switcherOpen, !event.flags.contains(.maskCommand) { closeAppSwitcher(.committed) }
            return passThrough
        }
        guard type == .keyDown else { return passThrough }
        let combo = KeyCombo(
            keyCode: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)),
            modifiers: KeyCombo.normalize(event.flags)
        )
        let bindings = self.bindings
        let bound = bindings[combo] ?? bindings[combo.withEitherOption]
        guard let command = bound, !suspended else {
            if let bound { debugLog("tap: '\(bound)' ignored; bindings suspended") }
            trackAppSwitcher(keyCode: combo.keyCode, flags: event.flags)
            return passThrough
        }
        debugLog("tap: dispatching '\(command)'")
        let eventTimestamp = event.timestamp
        let tapNs = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async { [weak self] in
            Profiler.keyDispatched(eventTimestamp: eventTimestamp, tapNs: tapNs)
            self?.handler?(command)
        }
        return nil
    }

    /// Only call this for a key that shoji passes through; the Dock doesn't
    /// receive a key that shoji consumes.
    private func trackAppSwitcher(keyCode: CGKeyCode, flags: CGEventFlags) {
        let commandHeld = flags.contains(.maskCommand)
        if switcherOpen {
            if !commandHeld {
                closeAppSwitcher(.committed)
            } else if Int(keyCode) == kVK_Escape || Int(keyCode) == kVK_ANSI_Period {
                closeAppSwitcher(.cancelled)
            }
            return
        }
        guard commandHeld, Int(keyCode) == kVK_Tab,
              flags.isDisjoint(with: [.maskControl, .maskAlternate]) else { return }
        switcherOpen = true
        report(.opened)
    }

    private func closeAppSwitcher(_ phase: AppSwitcherPhase) {
        switcherOpen = false
        report(phase)
    }

    private func report(_ phase: AppSwitcherPhase) {
        debugLog("tap: app switcher \(phase)")
        deliver { [weak self] in self?.appSwitcherHandler?(phase) }
    }
}
