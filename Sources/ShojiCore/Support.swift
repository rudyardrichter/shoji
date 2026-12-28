import AppKit

// MARK: - Logging

extension String: @retroactive Error {}

func log(_ message: String) {
    // The `write` that doesn't throw aborts the process if the disk is full.
    try? FileHandle.standardError.write(contentsOf: Data("\(ProcessInfo.processInfo.processName): \(message)\n".utf8))
}

/// Verbose tracing, enabled with --debug or SHOJI_DEBUG=1.
var debugEnabled = false

private let debugClock: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
}()

func debugLog(_ message: @autoclosure () -> String) {
    guard debugEnabled else { return }
    log("[\(debugClock.string(from: Date()))] " + message())
}

// MARK: - Coordinates
//
// The Accessibility API uses "screen coordinates": origin at the top-left of
// the primary screen, y growing downward. Everything inside shoji uses AX
// coordinates.

var primaryScreenHeight: CGFloat {
    // NSScreen.screens.first is the screen with the menu bar and the origin.
    NSScreen.screens.first?.frame.height ?? 0
}

func axToCocoa(_ rect: CGRect) -> CGRect {
    CGRect(x: rect.minX,
           y: primaryScreenHeight - rect.minY - rect.height,
           width: rect.width,
           height: rect.height)
}

/// The vertical flip is its own inverse.
func cocoaToAX(_ rect: CGRect) -> CGRect { axToCocoa(rect) }

extension CGRect {
    func differs(from other: CGRect, tolerance: CGFloat) -> Bool {
        abs(minX - other.minX) > tolerance || abs(minY - other.minY) > tolerance
            || abs(width - other.width) > tolerance || abs(height - other.height) > tolerance
    }

    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// `frame` is the usable area (no menu bar, no Dock) in AX coordinates;
/// `full` is the whole display.
struct ScreenInfo: Equatable {
    let id: UInt32
    let name: String
    let frame: CGRect
    let full: CGRect
}

func currentScreens() -> [ScreenInfo] {
    NSScreen.screens.map { screen in
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return ScreenInfo(id: number?.uint32Value ?? 0, name: screen.localizedName,
                          frame: cocoaToAX(screen.visibleFrame), full: cocoaToAX(screen.frame))
    }
}

/// Where windows on hidden workspaces are parked, leaving one point visible
/// (macOS doesn't allow fully off-screen positions).
func hiddenCornerPoint(for screens: [ScreenInfo]) -> CGPoint {
    guard let last = screens.max(by: { ($0.full.maxX, $0.full.maxY) < ($1.full.maxX, $1.full.maxY) })
    else { return .zero }
    return CGPoint(x: last.full.maxX - 1, y: last.full.maxY - 1)
}

// MARK: - State files

/// Files that shoji keeps between runs.
enum StateFile {
    static func path(_ name: String) -> String {
        ("~/.local/state/shoji/\(name)" as NSString).expandingTildeInPath
    }

    static func write(_ data: Data, to path: String) {
        let directory = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: directory,
                                                 withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

/// Names of the apps that didn't hide when shoji called `hide()`.
enum HideResistanceStore {
    static let path = StateFile.path("hide_resistant")

    static func load() -> Set<String> {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").map(String.init))
    }

    static func save(_ names: Set<String>) {
        StateFile.write(Data((names.sorted().joined(separator: "\n") + "\n").utf8), to: path)
    }
}

/// Two window managers would move each other's windows.
enum InstanceLock {
    static let path = StateFile.path("lock")

    /// False if another process has the lock. The kernel releases it when the
    /// process exits.
    static func acquire(at path: String) -> Bool {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        let file = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard file >= 0 else {
            log("can't open \(path): \(String(cString: strerror(errno)))")
            return true
        }
        return flock(file, LOCK_EX | LOCK_NB) == 0
    }
}

// MARK: - Colors

extension NSColor {
    /// `#rrggbb` or `#rrggbbaa`.
    static func fromHex(_ hex: String) -> NSColor? {
        let hex = hex.trimmingCharacters(in: .whitespaces)
        let digits = hex.dropFirst()
        guard hex.hasPrefix("#"), digits.count == 6 || digits.count == 8,
              let value = UInt64(digits, radix: 16) else { return nil }
        let rgba = digits.count == 8 ? value : value << 8 | 0xFF
        func channel(_ shift: UInt64) -> CGFloat { CGFloat(rgba >> shift & 0xFF) / 255 }
        return NSColor(srgbRed: channel(24), green: channel(16), blue: channel(8), alpha: channel(0))
    }
}

// MARK: - Notifications

extension Notification {
    /// The app that an NSWorkspace notification is about.
    var runningApplication: NSRunningApplication? {
        userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    }
}

// MARK: - Tokenizer

func tokenize(_ line: String) -> [String] {
    var tokens: [String] = []
    var current = ""
    var inQuotes = false
    var iterator = line.makeIterator()
    while let ch = iterator.next() {
        if ch == "\"" {
            inQuotes.toggle()
        } else if ch == "\\" && inQuotes {
            if let next = iterator.next() { current.append(next) }
        } else if (ch == " " || ch == "\t") && !inQuotes {
            if !current.isEmpty { tokens.append(current); current = "" }
        } else {
            current.append(ch)
        }
    }
    if !current.isEmpty { tokens.append(current) }
    return tokens
}
