import AppKit

// MARK: - WindowBackend: the manager's window-system calls

enum FrameWrite {
    /// For a window that already has the right size.
    case move(AXWindow, to: CGPoint)
    case resize(AXWindow, to: CGRect)

    var window: AXWindow {
        switch self {
        case .move(let window, _), .resize(let window, _): return window
        }
    }
    var pid: pid_t { window.pid }

    func with(_ window: AXWindow) -> FrameWrite {
        switch self {
        case .move(_, let origin): return .move(window, to: origin)
        case .resize(_, let frame): return .resize(window, to: frame)
        }
    }
}

/// Whether a window is in macOS fullscreen (the green button), and its frame there.
enum NativeFullscreen {
    case off
    case on(CGRect)
}

/// The state of apps and windows, read without blocking the main thread.
struct Survey {
    /// Without the apps that didn't answer.
    var windows: [pid_t: [AXWindow]] = [:]
    var liveness: [AXWindow: WindowLiveness] = [:]
    /// Without the windows whose app didn't answer, as are the two below.
    var minimized: [AXWindow: Bool] = [:]
    var titles: [AXWindow: String] = [:]
    var nativeFullscreen: [AXWindow: NativeFullscreen] = [:]
}

/// The calls that shoji didn't make to an app because it was busy.
struct MissedCalls {
    /// One for each window. A move after a resize is merged into it.
    fileprivate(set) var writes: [AXWindow: FrameWrite] = [:]
    fileprivate(set) var unminimized: Set<AXWindow> = []
    fileprivate(set) var raise = false
    fileprivate(set) var focus = false
}

/// The apps that didn't answer a call in time. Main thread only.
struct BusyApps {
    private var apps: [pid_t: MissedCalls] = [:]
    var pids: Set<pid_t> { Set(apps.keys) }

    func contains(_ pid: pid_t) -> Bool { apps[pid] != nil }

    /// Returns false if the app was busy already.
    mutating func insert(_ pid: pid_t) -> Bool {
        guard apps[pid] == nil else { return false }
        apps[pid] = MissedCalls()
        return true
    }

    mutating func remove(_ pid: pid_t) -> MissedCalls? { apps.removeValue(forKey: pid) }

    // These do nothing if the app isn't busy.

    mutating func missed(_ write: FrameWrite) {
        guard let app = apps[write.pid] else { return }
        if case .move(let window, let origin) = write, case .resize(_, let frame)? = app.writes[window] {
            apps[write.pid]?.writes[window] = .resize(window, to: CGRect(origin: origin, size: frame.size))
        } else {
            apps[write.pid]?.writes[write.window] = write
        }
    }
    mutating func missedUnminimize(_ window: AXWindow) { apps[window.pid]?.unminimized.insert(window) }
    mutating func missedRaise(_ pid: pid_t) { apps[pid]?.raise = true }
    mutating func missedFocus(_ pid: pid_t) { apps[pid]?.focus = true }

    /// The frame that the window will have.
    func frame(of window: AXWindow) -> CGRect? {
        guard case .resize(_, let frame)? = apps[window.pid]?.writes[window] else { return nil }
        return frame
    }
}

/// While an app is busy, the reads return nil or false without asking it, except
/// that `frame` returns the frame of a missed resize. `onAnswer` gets the calls
/// that weren't made.
protocol WindowBackend: AnyObject {
    func title(of window: AXWindow) -> String?
    func appName(pid: pid_t) -> String?
    /// When the process started, in microseconds. The OS reuses pids, so a
    /// pid and a start time identify one process.
    func launchTime(pid: pid_t) -> Int64?
    func role(of window: AXWindow) -> String?
    func isStandardWindow(_ window: AXWindow) -> Bool
    func isResizable(_ window: AXWindow) -> Bool
    /// A popup the app draws as a real window (Chrome's extensions menu).
    func isTransientPopup(_ window: AXWindow) -> Bool
    func isMinimized(_ window: AXWindow) -> Bool?
    func nativeFullscreen(of window: AXWindow) -> NativeFullscreen?
    func frame(of window: AXWindow) -> CGRect?
    func size(of window: AXWindow) -> CGSize?
    func setFrame(_ window: AXWindow, _ rect: CGRect)
    func setPosition(_ window: AXWindow, _ point: CGPoint)
    /// Returns after all the writes. Only writes to the same app are in order.
    func write(_ writes: [FrameWrite])
    func raise(_ window: AXWindow)
    func focus(_ window: AXWindow)
    func close(_ window: AXWindow)
    func unminimize(_ window: AXWindow)
    /// Only returns false if there's no such app. Hiding is asynchronous and
    /// some apps (Steam, some games) never hide, so the caller must confirm
    /// with `isAppHidden` and park the windows of an app that doesn't hide.
    @discardableResult
    func hideApp(pid: pid_t) -> Bool
    func unhideApp(pid: pid_t)
    /// Activates Finder and returns its pid.
    @discardableResult
    func activateFallback() -> pid_t?
    /// The pid `activateFallback` activates. Finder can have windows that shoji
    /// manages, and activating it unhides them.
    func fallbackPid() -> pid_t?
    func isAppHidden(pid: pid_t) -> Bool
    /// Parking or closing a window doesn't change the frontmost app; cmd-tab,
    /// the Dock, a click, `focus`, `activateFallback` and hiding the frontmost
    /// app do.
    func frontmostPid() -> pid_t?
    /// nil if the list couldn't be read (an AX error or a timeout). The caller
    /// must then keep the app's windows.
    func windowsOfApp(pid: pid_t) -> [AXWindow]?
    func focusedWindow(pid: pid_t) -> AXWindow?
    /// The window-server ID, which stays the same when the app recreates the
    /// AX element (Chromium does).
    func windowID(of window: AXWindow) -> UInt32?
    /// Whether the window server has a window with this ID; true if that
    /// can't be read. AppKit keeps a closed native tab's window there
    /// (offscreen), so true doesn't mean the window is open.
    func isOSWindowAlive(id: UInt32) -> Bool
    /// Whether the window server shows the window. An app can read as unhidden
    /// before it does. nil if there's no such window or that can't be read.
    func isOSWindowOnScreen(id: UInt32) -> Bool?
    /// Calls `ready` on the main thread, always after this function returns, once
    /// the app answers the registration for its notifications. nil if there's no
    /// such app or it doesn't answer in time.
    func observe(pid: pid_t, handler: @escaping (AXEvent) -> Void, ready: @escaping (WindowObserver?) -> Void)
    /// Whether the app didn't answer a call in time and hasn't answered since.
    func isBusy(pid: pid_t) -> Bool
    /// Called when a busy app answers, with its windows.
    var onAnswer: (pid_t, [AXWindow]?, MissedCalls) -> Void { get set }
    /// Makes the missed writes, and calls busy apps from then on. shoji exits, so
    /// it can't wait for their answers.
    func stopSkippingBusyApps()
    /// Reads the window lists of the apps and the state of the windows without
    /// blocking, and calls `done` on the main thread.
    func survey(pids: [pid_t], windows: [AXWindow], done: @escaping (Survey) -> Void)
}

// MARK: - Live backend

final class AXBackend: WindowBackend {
    // MARK: busy apps

    private var busy = BusyApps()
    private var skipsBusyApps = true
    /// The timeout for the calls that a slow app missed, or it would never get
    /// them. It doubles each time the app is too slow for them again.
    private struct Patience {
        var seconds = AXTimeouts.whileRunning
        var raisedAt = Date()
        var hasExpired: Bool { Date().timeIntervalSince(raisedAt) > 60 }
    }
    private var patience: [pid_t: Patience] = [:]
    /// True while an app gets the calls it missed. Its patience then applies to
    /// every app, since a raise can involve them all.
    private var isCatchingUp = false
    var onAnswer: (pid_t, [AXWindow]?, MissedCalls) -> Void = { _, _, _ in }

    func isBusy(pid: pid_t) -> Bool {
        markBusyApps()
        return busy.contains(pid)
    }

    func stopSkippingBusyApps() {
        skipsBusyApps = false
        write(busy.pids.compactMap { busy.remove($0) }.flatMap(\.writes.values))
    }

    private func ask<T>(_ pid: pid_t, orElse fallback: T, _ call: () -> T) -> T {
        guard !busy.contains(pid) else { return fallback }
        let answer = call()
        markBusyApps()
        return busy.contains(pid) ? fallback : answer
    }

    private func markBusyApps() {
        for pid in AXTimeouts.take() where skipsBusyApps && busy.insert(pid) {
            debugLog("busy: pid \(pid) didn't answer; not waiting for it")
            var delay = 0.0
            if isCatchingUp {
                let seconds = min((patience[pid] ?? Patience()).seconds * 2, 1)
                patience[pid] = Patience(seconds: seconds)
                // The main thread was blocked for at least `seconds`.
                delay = Double(seconds) * 3
            }
            awaitAnswer(from: pid, after: delay)
        }
    }

    private func awaitAnswer(from pid: pid_t, after delay: TimeInterval) {
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delay) { [weak self] in
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, AXTimeouts.inBackground)
            var list: CFTypeRef?
            let asked = Date()
            let result = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &list)
            // An app without an AX server fails at once, every time.
            let failedAtOnce = Date().timeIntervalSince(asked) < 0.1
            let windows = (list as? [AXUIElement])?.map { AXWindow(element: $0, pid: pid) }
            let hasExited = kill(pid, 0) != 0 && errno == ESRCH
            DispatchQueue.main.async {
                guard let self else { return }
                if hasExited {
                    _ = self.busy.remove(pid)
                    self.patience[pid] = nil
                } else if result == .cannotComplete {
                    self.awaitAnswer(from: pid, after: failedAtOnce ? min(max(delay * 2, 0.02), 3) : 0)
                } else {
                    self.answered(pid, windows)
                }
            }
        }
    }

    private func answered(_ pid: pid_t, _ windows: [AXWindow]?) {
        guard let missed = busy.remove(pid) else { return }
        debugLog("busy: pid \(pid) answers again; it missed \(missed.writes.count) write(s)")
        if patience[pid]?.hasExpired == true { patience[pid] = nil }
        AXTimeouts.set((patience[pid] ?? Patience()).seconds)
        isCatchingUp = true
        onAnswer(pid, windows, missed)
        isCatchingUp = false
        AXTimeouts.set(AXTimeouts.whileRunning)
    }

    // MARK: windows

    func title(of window: AXWindow) -> String? { ask(window.pid, orElse: nil) { window.title } }
    func appName(pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.localizedName
    }
    func launchTime(pid: pid_t) -> Int64? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        // The call succeeds with size 0 when there's no such process.
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec)
    }
    func role(of window: AXWindow) -> String? { ask(window.pid, orElse: nil) { window.role } }
    func isStandardWindow(_ window: AXWindow) -> Bool { ask(window.pid, orElse: false) { window.isStandard } }
    func isResizable(_ window: AXWindow) -> Bool { ask(window.pid, orElse: false) { window.isResizable } }
    func isTransientPopup(_ window: AXWindow) -> Bool { ask(window.pid, orElse: false) { window.isTransientPopup } }
    func isMinimized(_ window: AXWindow) -> Bool? { ask(window.pid, orElse: nil) { window.isMinimized } }
    func nativeFullscreen(of window: AXWindow) -> NativeFullscreen? {
        ask(window.pid, orElse: nil) { window.nativeFullscreen }
    }
    func frame(of window: AXWindow) -> CGRect? {
        busy.frame(of: window) ?? ask(window.pid, orElse: nil) { window.frame }
    }
    func size(of window: AXWindow) -> CGSize? { ask(window.pid, orElse: nil) { window.size } }
    func setFrame(_ window: AXWindow, _ rect: CGRect) { write([.resize(window, to: rect)]) }
    func setPosition(_ window: AXWindow, _ point: CGPoint) { write([.move(window, to: point)]) }
    /// An app only answers after it has resized its window, so write to all apps
    /// at the same time.
    func write(_ writes: [FrameWrite]) {
        let apps = Array(Dictionary(grouping: writes.filter { !busy.contains($0.pid) }, by: \.pid))
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            let (pid, writes) = apps[i]
            Quarantine.withoutWindowMoveAnimation(pid: pid, evenIfBusy: !skipsBusyApps) {
                for write in writes {
                    let answered: Bool
                    switch write {
                    case .move(let window, let origin): answered = window.setPosition(origin)
                    case .resize(let window, let frame): answered = window.setFrame(frame)
                    }
                    if !answered, skipsBusyApps { return }
                }
            }
        }
        markBusyApps()
        for write in writes { busy.missed(write) }
    }
    func raise(_ window: AXWindow) {
        ask(window.pid, orElse: ()) { window.raise() }
        busy.missedRaise(window.pid)
    }
    func focus(_ window: AXWindow) {
        if busy.contains(window.pid) { window.activateApp() } else { window.focus() }
        markBusyApps()
        busy.missedFocus(window.pid)
    }
    /// Closing doesn't have to be in order with other calls, so it never blocks.
    func close(_ window: AXWindow) {
        DispatchQueue.global().async {
            AXTimeouts.unrecorded {
                let deadline = Date(timeIntervalSinceNow: 10)
                while Date() < deadline {
                    if let list = ShojiCore.windowsOfApp(pid: window.pid, timeout: AXTimeouts.inBackground),
                       AXTimeouts.patiently(window, in: list, { $0.close() }) { return }
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
        }
    }
    func unminimize(_ window: AXWindow) {
        ask(window.pid, orElse: ()) { window.unminimize() }
        busy.missedUnminimize(window)
    }

    func survey(pids: [pid_t], windows: [AXWindow], done: @escaping (Survey) -> Void) {
        let byApp = Dictionary(grouping: windows, by: \.pid)
        let apps = Array(Set(pids).union(byApp.keys).subtracting(busy.pids))
        var survey = Survey()
        for window in windows { survey.liveness[window] = .unknown }
        DispatchQueue.global(qos: .userInitiated).async {
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: apps.count) { i in
                AXTimeouts.unrecorded {
                    let pid = apps[i]
                    let list = ShojiCore.windowsOfApp(pid: pid, timeout: AXTimeouts.inBackground)
                    lock.withLock { survey.windows[pid] = list }
                    for window in byApp[pid] ?? [] {
                        let (liveness, minimized, title, fullscreen) = AXTimeouts.patiently(window, in: list ?? []) {
                            let liveness = $0.liveness
                            return liveness == .alive ? (liveness, $0.isMinimized, $0.title, $0.nativeFullscreen)
                                : (liveness, nil, nil, nil)
                        }
                        if liveness == .unknown { return }
                        lock.withLock {
                            survey.liveness[window] = liveness
                            survey.minimized[window] = minimized
                            survey.titles[window] = title
                            survey.nativeFullscreen[window] = fullscreen
                        }
                    }
                }
            }
            DispatchQueue.main.async { [survey] in done(survey) }
        }
    }

    // MARK: apps

    @discardableResult
    func hideApp(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated else { return false }
        if app.isHidden { return true }
        // hide() can return false even when the app hides milliseconds later.
        _ = app.hide()
        return true
    }
    func unhideApp(pid: pid_t) { NSRunningApplication(processIdentifier: pid)?.unhide() }
    @discardableResult
    func activateFallback() -> pid_t? {
        // Finder is always running and macOS always activates it; macOS may
        // not activate shoji, a windowless accessory app.
        let finder = self.finder
        finder?.activate(options: [])
        return finder?.processIdentifier
    }
    func fallbackPid() -> pid_t? { finder?.processIdentifier }
    private var finder: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
    }
    func isAppHidden(pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
    }
    func frontmostPid() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
    func windowsOfApp(pid: pid_t) -> [AXWindow]? { ask(pid, orElse: nil) { ShojiCore.windowsOfApp(pid: pid) } }
    func focusedWindow(pid: pid_t) -> AXWindow? { ask(pid, orElse: nil) { focusedWindowOfApp(pid: pid) } }
    func windowID(of window: AXWindow) -> UInt32? {
        ask(window.pid, orElse: nil) { Quarantine.windowID(of: window.element) }
    }
    func isOSWindowAlive(id: UInt32) -> Bool {
        description(ofWindow: id).map { !$0.isEmpty } ?? true
    }
    func isOSWindowOnScreen(id: UInt32) -> Bool? {
        // The key is only present for a window on screen.
        description(ofWindow: id)?.first.map { $0[kCGWindowIsOnscreen as String] as? Bool ?? false }
    }
    /// `register` blocks until the app answers, so it runs on another thread.
    func observe(pid: pid_t, handler: @escaping (AXEvent) -> Void, ready: @escaping (WindowObserver?) -> Void) {
        DispatchQueue.global(qos: .userInteractive).async {
            let observer = AppObserver(pid: pid, handler: handler)
            let deadline = Date(timeIntervalSinceNow: 10)
            var answered = observer?.register() ?? false
            var pause = 0.02
            while let observer, !answered, Date() < deadline {
                Thread.sleep(forTimeInterval: pause)
                pause = min(pause * 1.2, 0.5)
                answered = observer.register()
            }
            DispatchQueue.main.async {
                if answered { observer?.listen() }
                ready(answered ? observer : nil)
            }
        }
    }
    /// Empty if there's no such window, and nil if that can't be read.
    private func description(ofWindow id: UInt32) -> [[String: Any]]? {
        // CGWindowListCreateDescriptionFromArray requires raw CGWindowID values
        // (nil callbacks); for an array of CFNumbers it returns an empty list.
        var value: UnsafeRawPointer? = UnsafeRawPointer(bitPattern: UInt(id))
        guard value != nil, let array = CFArrayCreate(kCFAllocatorDefault, &value, 1, nil) else { return nil }
        return CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]]
    }
}
