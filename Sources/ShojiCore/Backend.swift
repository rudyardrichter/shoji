import AppKit

// MARK: - WindowBackend: the manager's window-system calls

enum FrameWrite {
    /// For a window that already has the right size.
    case move(AXWindow, to: CGPoint)
    case resize(AXWindow, to: CGRect)

    var pid: pid_t {
        switch self {
        case .move(let window, _), .resize(let window, _): return window.pid
        }
    }
}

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
    func isMinimized(_ window: AXWindow) -> Bool
    func liveness(of window: AXWindow) -> WindowLiveness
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
}

extension WindowBackend {
    func write(_ writes: [FrameWrite]) {
        for write in writes { apply(write) }
    }

    fileprivate func apply(_ write: FrameWrite) {
        switch write {
        case .move(let window, let origin): setPosition(window, origin)
        case .resize(let window, let frame): setFrame(window, frame)
        }
    }
}

// MARK: - Live backend

final class AXBackend: WindowBackend {
    func title(of window: AXWindow) -> String? { window.title }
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
    func role(of window: AXWindow) -> String? { window.role }
    func isStandardWindow(_ window: AXWindow) -> Bool { window.isStandard }
    func isResizable(_ window: AXWindow) -> Bool { window.isResizable }
    func isTransientPopup(_ window: AXWindow) -> Bool { window.isTransientPopup }
    func isMinimized(_ window: AXWindow) -> Bool { window.isMinimized }
    func liveness(of window: AXWindow) -> WindowLiveness { window.liveness }
    func frame(of window: AXWindow) -> CGRect? { window.frame }
    func size(of window: AXWindow) -> CGSize? { window.size }
    func setFrame(_ window: AXWindow, _ rect: CGRect) {
        Quarantine.withoutWindowMoveAnimation(pid: window.pid) {
            window.setFrame(rect)
        }
    }
    func setPosition(_ window: AXWindow, _ point: CGPoint) {
        Quarantine.withoutWindowMoveAnimation(pid: window.pid) {
            window.setPosition(point)
        }
    }
    /// An app only answers after it has resized its window, so write to all apps
    /// at the same time.
    func write(_ writes: [FrameWrite]) {
        let apps = Array(Dictionary(grouping: writes, by: \.pid).values)
        DispatchQueue.concurrentPerform(iterations: apps.count) { i in
            for write in apps[i] { apply(write) }
        }
    }
    func raise(_ window: AXWindow) { window.raise() }
    func focus(_ window: AXWindow) { window.focus() }
    func close(_ window: AXWindow) { window.close() }
    func unminimize(_ window: AXWindow) { window.unminimize() }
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
    func windowsOfApp(pid: pid_t) -> [AXWindow]? { ShojiCore.windowsOfApp(pid: pid) }
    func focusedWindow(pid: pid_t) -> AXWindow? { focusedWindowOfApp(pid: pid) }
    func windowID(of window: AXWindow) -> UInt32? { Quarantine.windowID(of: window.element) }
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
