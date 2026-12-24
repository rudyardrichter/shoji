import AppKit
@testable import ShojiCore

// MARK: - Simulated backend

/// An in-memory window system for the selftest. Like real apps, it reports
/// frame changes as later events and can round a window's height to a cell
/// grid (`heightGrid`), as terminals do.
final class SimBackend: WindowBackend {
    struct SimWindow {
        var frame: CGRect
        var title: String
        var appName: String
        var minimized = false
        var hidden = false
        var valid = true
        /// A closed window that the window server still lists.
        var orderedOut = false
        var standard = true
        var resizable = true
        var heightGrid: CGFloat?
        var refusesHide = false
        /// In Gecko apps AXRaise is makeKeyAndOrderFront, so raising a window
        /// makes it the app's focused window and posts a focus event, even if
        /// the app isn't frontmost, and even for its focused window (Messages).
        var raiseFocuses = false
        /// When shoji focuses this window, the app activates but keeps its own
        /// focused window.
        var declinesFocus = false
        /// A popup drawn as a real window (Chrome), which the app reports as
        /// its focused window as soon as it opens.
        var popup = false
        var id: UInt32 = 0
    }

    private(set) var windows: [AXWindow: SimWindow] = [:]
    /// Creation order, since `kAXWindowsAttribute` lists windows in a stable
    /// order.
    private var order: [AXWindow] = []
    /// Every window, from front to back. A hidden app's windows keep their order.
    private(set) var stack: [AXWindow] = []
    /// Apps that are no longer hidden, but whose windows macOS doesn't show yet.
    private var showing: Set<pid_t> = []
    /// Apps whose windows don't show after an unhide until the test takes them
    /// out of this set.
    var slowToShow: Set<pid_t> = []
    /// Called when an unhidden app's windows have shown.
    var onShow: (() -> Void)?
    private var focusedByPid: [pid_t: AXWindow] = [:]
    private var pending: [AXEvent] = []
    private var nextPid: pid_t = 20_000
    private var nextWindowID: UInt32 = 0
    private(set) var activePid: pid_t?

    /// Changes macOS makes after the backend call returns; `settleRequests`
    /// applies them.
    private enum Request {
        case hide(pid_t, deferred: Bool)
        case show(pid_t)
        case activate(pid_t)
        case rekey(AXWindow)
        case frontmost(pid_t)
        case orderOut(AXWindow, released: Bool)
        case register(pid_t, (WindowObserver?) -> Void)
    }
    private var requests: [Request] = []

    var hasUndeferredRequests: Bool {
        requests.contains {
            switch $0 {
            case .hide(_, true): return false
            case .show(let pid): return !slowToShow.contains(pid)
            case .register(let pid, _): return !unresponsivePids.contains(pid)
            default: return true
            }
        }
    }

    /// When set, a hide only takes effect at
    /// `settleRequests(includingDeferredHides: true)`, which can be after an
    /// unhide.
    var asyncHides = false

    func settleRequests(includingDeferredHides: Bool = false) {
        let outstanding = requests
        requests.removeAll()
        for request in outstanding {
            switch request {
            case .hide(_, true) where !includingDeferredHides:
                requests.append(request)
            case .hide(let pid, _):
                setHidden(true, pid: pid)
                promoteAfterHiding(pid)
            case .show(let pid) where slowToShow.contains(pid):
                requests.append(request)
            case .show(let pid):
                show(pid)
            case .activate(let pid):
                activePid = pid
                if let window = focusedByPid[pid] { bringToFront([window]) }
                pending.append(.appActivated(pid))
            case .frontmost(let pid):
                activePid = pid
            case .orderOut(let window, let released):
                if released { vanish(window) } else { windows[window]?.orderedOut = true }
            case .register(let pid, _) where unresponsivePids.contains(pid):
                requests.append(request)
            case .register(_, let ready):
                ready(Observer(sim: self))
            case .rekey(let window):
                guard windows[window] != nil else { continue }
                focusedByPid[window.pid] = window
                pending.append(.focusChanged(window.pid))
            }
        }
    }

    private func setHidden(_ hidden: Bool, pid: pid_t) {
        for window in order where window.pid == pid { windows[window]?.hidden = hidden }
        if hidden { showing.remove(pid) }
    }

    /// `isAppHidden` changes at once, and the windows show later.
    private func unhide(_ pid: pid_t) {
        guard windows.contains(where: { $0.key.pid == pid && $0.value.hidden }) else { return }
        setHidden(false, pid: pid)
        showing.insert(pid)
        requests.append(.show(pid))
    }

    /// macOS puts an unhidden app's windows in front of every app but the
    /// active one.
    private func show(_ pid: pid_t) {
        guard showing.remove(pid) != nil else { return }
        let shown = stack.filter { $0.pid == pid }
        stack.removeAll { $0.pid == pid }
        let behindActive = stack.lastIndex { $0.pid == activePid && isOnScreen($0) }.map { $0 + 1 } ?? 0
        stack.insert(contentsOf: shown, at: behindActive)
        onShow?()
    }

    private func bringToFront(_ front: [AXWindow]) {
        stack.removeAll(where: front.contains)
        stack.insert(contentsOf: front, at: 0)
    }

    private func isOnScreen(_ window: AXWindow) -> Bool {
        windows[window].map { !$0.hidden && !$0.minimized && !$0.orderedOut && !showing.contains(window.pid) } ?? false
    }

    private func dropActivationRequests() {
        requests.removeAll { if case .activate = $0 { return true } else { return false } }
    }

    /// The user activates the app (cmd-tab, the Dock, a click). macOS makes it
    /// frontmost, then notifies.
    func userActivates(_ window: AXWindow) {
        guard windows[window] != nil else { return }
        setHidden(false, pid: window.pid)
        showing.remove(window.pid)
        focusedByPid[window.pid] = window
        activePid = window.pid
        bringToFront([window])
        dropActivationRequests()
        pending.append(.appActivated(window.pid))
    }

    /// When the frontmost app hides, macOS makes another visible app frontmost,
    /// whatever workspace its windows are on.
    private func promoteAfterHiding(_ pid: pid_t) {
        guard activePid == pid else { return }
        promotions += 1
        guard let next = order.first(where: {
            windows[$0].map { !$0.hidden && !$0.minimized } ?? false
        }) else {
            activePid = nil
            return
        }
        activePid = next.pid
        focusedByPid[next.pid] = next
        pending.append(.appActivated(next.pid))
    }

    /// Times the frontmost app hid.
    private(set) var promotions = 0
    /// Apps for which the OS ignores an activation request from shoji.
    var ignoresActivation: Set<pid_t> = []

    private(set) var setFrameCalls = 0
    private(set) var setPositionCalls = 0
    private(set) var hideAppCalls = 0
    private(set) var raiseCalls = 0
    /// In production each focus raises and activates an app, so a burst
    /// flickers.
    private(set) var focusCalls = 0
    private(set) var activateFallbackCalls = 0
    /// In production each read blocks the main thread for up to the AX timeout.
    private(set) var focusedWindowCalls = 0

    /// Apps whose frame, liveness, window-list and focused-window reads time out.
    var unresponsivePids: Set<pid_t> = []
    /// For a busy app, each frame read blocks shoji for the AX timeout.
    private(set) var frameReads = 0
    private(set) var positionWrites: [AXWindow] = []
    private(set) var raises: [AXWindow] = []
    /// Each `unhideApp` call, with the app that was active. macOS shows the
    /// unhidden windows in front of every app but that one.
    private(set) var unhides: [(pid: pid_t, active: pid_t?)] = []
    private(set) var visibleMoves = 0
    /// The `visibleMoves` that took the window off the displays.
    private(set) var visibleExits = 0
    var displays: [CGRect] = []

    private func countVisibleMove(to frame: CGRect) {
        visibleMoves += 1
        // A parked window keeps one point on the display.
        let inView = displays.contains {
            let part = $0.intersection(frame)
            return !part.isNull && part.width * part.height > 1
        }
        if !displays.isEmpty, !inView { visibleExits += 1 }
    }

    func addWindow(title: String, appName: String, frame: CGRect,
                   heightGrid: CGFloat? = nil, ownPid: pid_t? = nil,
                   refusesHide: Bool = false, resizable: Bool = true,
                   raiseFocuses: Bool = false, declinesFocus: Bool = false,
                   popup: Bool = false) -> AXWindow {
        let pid: pid_t
        if let ownPid { pid = ownPid } else { nextPid += 1; pid = nextPid }
        // Only the element's identity matters; each window requires its own.
        nextPid += 1
        let element = AXUIElementCreateApplication(nextPid)
        let window = AXWindow(element: element, pid: pid)
        nextWindowID += 1
        let appName = windows.first { $0.key.pid == pid }?.value.appName ?? appName
        windows[window] = SimWindow(frame: frame, title: title, appName: appName,
                                    resizable: resizable, heightGrid: heightGrid,
                                    refusesHide: refusesHide, raiseFocuses: raiseFocuses,
                                    declinesFocus: declinesFocus, popup: popup,
                                    id: nextWindowID)
        order.append(window)
        stack.insert(window, at: 0)
        if focusedByPid[pid] == nil || popup { focusedByPid[pid] = window }
        return window
    }

    /// The user (or the app) minimizes a window; AX reports it a moment later.
    func minimize(_ window: AXWindow) {
        guard windows[window] != nil else { return }
        windows[window]?.minimized = true
        pending.append(.minimizeChanged(window))
    }

    /// Models a transient failure to hide (a busy machine at the wrong moment).
    func setRefusesHide(_ refuses: Bool, for window: AXWindow) {
        windows[window]?.refusesHide = refuses
    }

    /// The window is destroyed with no event (a crash, a missed notification).
    func vanish(_ window: AXWindow) {
        windows[window] = nil
        order.removeAll { $0 == window }
        stack.removeAll { $0 == window }
    }

    /// An invalid window has no AX element but keeps its OS window, like a
    /// closed native tab (Ghostty, Terminal).
    func setValid(_ valid: Bool, for window: AXWindow) {
        windows[window]?.valid = valid
    }

    /// The app closes the window. macOS destroys its AX element first and takes
    /// it off the screen later. If it isn't released, like a native tab, the
    /// window server lists it from then on.
    func closeSlowly(_ window: AXWindow, released: Bool = true) {
        guard windows[window] != nil else { return }
        windows[window]?.valid = false
        pending.append(.windowDestroyed(window.element, window.pid))
        requests.append(.orderOut(window, released: released))
    }

    /// The app replaces the window's AX element with a new one (Chromium
    /// does). Returns the new window.
    func churnElement(_ window: AXWindow) -> AXWindow {
        guard let sim = windows[window] else { return window }
        windows[window] = nil
        nextPid += 1
        let replacement = AXWindow(element: AXUIElementCreateApplication(nextPid),
                                   pid: window.pid)
        windows[replacement] = sim
        if let i = order.firstIndex(of: window) { order[i] = replacement }
        if let i = stack.firstIndex(of: window) { stack[i] = replacement }
        focusedByPid[window.pid] = replacement
        pending.append(.windowDestroyed(window.element, window.pid))
        pending.append(.windowCreated(replacement))
        return replacement
    }

    func resetCounters() {
        setFrameCalls = 0
        setPositionCalls = 0
        hideAppCalls = 0
        raiseCalls = 0
        focusCalls = 0
        activateFallbackCalls = 0
        focusedWindowCalls = 0
        visibleMoves = 0
        visibleExits = 0
        frameReads = 0
        positionWrites = []
        raises = []
        unhides = []
        promotions = 0
    }

    func takePendingEvents() -> [AXEvent] {
        defer { pending.removeAll() }
        return pending
    }

    private func rounded(_ rect: CGRect, for sim: SimWindow) -> CGRect {
        guard let grid = sim.heightGrid else { return rect }
        var r = rect
        r.size.height = (rect.height / grid).rounded(.down) * grid
        return r
    }

    private func move(_ window: AXWindow, to frame: CGRect) {
        guard let sim = windows[window], sim.frame != frame else { return }
        if !sim.hidden { countVisibleMove(to: frame) }
        windows[window]?.frame = frame
        pending.append(.windowMovedOrResized(window))
    }

    // MARK: WindowBackend

    func title(of window: AXWindow) -> String? { windows[window]?.title }
    func appName(pid: pid_t) -> String? {
        windows.first { $0.key.pid == pid }?.value.appName
    }
    /// A test changes an entry to model a new process with an old pid.
    var launchTimes: [pid_t: Int64] = [:]
    func launchTime(pid: pid_t) -> Int64? {
        guard windows.keys.contains(where: { $0.pid == pid }) else { return nil }
        return launchTimes[pid] ?? Int64(pid) * 1_000_000
    }
    func role(of window: AXWindow) -> String? {
        windows[window] != nil ? kAXWindowRole : nil
    }
    func isStandardWindow(_ window: AXWindow) -> Bool { windows[window]?.standard ?? false }
    func isResizable(_ window: AXWindow) -> Bool { windows[window]?.resizable ?? false }
    func isTransientPopup(_ window: AXWindow) -> Bool { windows[window]?.popup ?? false }
    func isMinimized(_ window: AXWindow) -> Bool { windows[window]?.minimized ?? false }
    func liveness(of window: AXWindow) -> WindowLiveness {
        if unresponsivePids.contains(window.pid) { return .unknown }
        guard let sim = windows[window] else { return .dead }
        return sim.valid ? .alive : .dead
    }
    func frame(of window: AXWindow) -> CGRect? {
        frameReads += 1
        if unresponsivePids.contains(window.pid) { return nil }
        return windows[window]?.frame
    }
    func size(of window: AXWindow) -> CGSize? { windows[window]?.frame.size }

    func setFrame(_ window: AXWindow, _ rect: CGRect) {
        setFrameCalls += 1
        guard let sim = windows[window] else { return }
        move(window, to: rounded(rect, for: sim))
    }

    func setPosition(_ window: AXWindow, _ point: CGPoint) {
        setPositionCalls += 1
        positionWrites.append(window)
        guard let sim = windows[window] else { return }
        move(window, to: CGRect(origin: point, size: sim.frame.size))
    }

    func raise(_ window: AXWindow) {
        raiseCalls += 1
        raises.append(window)
        guard let sim = windows[window] else { return }
        if isOnScreen(window) {
            bringToFront([window])
        } else if let first = stack.firstIndex(where: { $0.pid == window.pid }) {
            // Only its place among its own app's windows changes.
            stack.removeAll { $0 == window }
            stack.insert(window, at: first)
        }
        guard sim.raiseFocuses else { return }
        requests.append(.rekey(window))
    }

    func focus(_ window: AXWindow) {
        guard let target = windows[window] else { return }
        focusCalls += 1
        // macOS unhides all of an app's windows when it activates the app.
        unhide(window.pid)
        if !target.declinesFocus { focusedByPid[window.pid] = window }
        if !ignoresActivation.contains(window.pid) { requests.append(.activate(window.pid)) }
    }

    /// Whether `close` works like `closeSlowly`.
    var closesSlowly = false

    func close(_ window: AXWindow) {
        guard windows[window] != nil else { return }
        if closesSlowly {
            closeSlowly(window)
            return
        }
        windows[window] = nil
        order.removeAll { $0 == window }
        stack.removeAll { $0 == window }
        pending.append(.windowDestroyed(window.element, window.pid))
    }

    func unminimize(_ window: AXWindow) {
        guard windows[window] != nil else { return }
        windows[window]?.minimized = false
        pending.append(.minimizeChanged(window))
    }

    @discardableResult
    func hideApp(pid: pid_t) -> Bool {
        hideAppCalls += 1
        let appWindows = windows.filter { $0.key.pid == pid }
        guard !appWindows.isEmpty else { return false }
        if appWindows.contains(where: { $0.value.refusesHide }) { return true }
        requests.append(.hide(pid, deferred: asyncHides))
        if !asyncHides { settleRequests() }
        return true
    }

    /// nil models Finder with no windows (pid -1). The pid of an added app
    /// models Finder with windows that shoji manages.
    var finderPid: pid_t?

    @discardableResult
    func activateFallback() -> pid_t? {
        activateFallbackCalls += 1
        let pid = finderPid ?? -1
        unhide(pid)
        requests.append(.activate(pid))
        return pid
    }

    func fallbackPid() -> pid_t? { finderPid ?? -1 }

    func isAppHidden(pid: pid_t) -> Bool {
        let appWindows = windows.filter { $0.key.pid == pid }
        return !appWindows.isEmpty && appWindows.allSatisfy { $0.value.hidden }
    }

    func frontmostPid() -> pid_t? { activePid }

    /// The app changes its own focused window, as it does when shoji parks or
    /// closes its focused window, or a helper window takes focus.
    func refocusWithoutActivating(_ window: AXWindow) {
        guard windows[window] != nil else { return }
        focusedByPid[window.pid] = window
        pending.append(.focusChanged(window.pid))
    }

    /// The user cmd-tabs to a hidden app. macOS posts the activation before it
    /// unhides the app; here the app stays hidden until shoji calls `unhideApp`
    /// or `focus`.
    func cmdTabToHidden(_ window: AXWindow) {
        guard windows[window] != nil else { return }
        focusedByPid[window.pid] = window
        activePid = window.pid
        pending.append(.appActivated(window.pid))
    }

    /// The user cmd-tabs to the app. macOS can post the activation before
    /// `frontmostApplication` changes, and then doesn't post another event.
    func cmdTabAnnouncedFirst(_ window: AXWindow) {
        guard windows[window] != nil else { return }
        focusedByPid[window.pid] = window
        dropActivationRequests()
        pending.append(.appActivated(window.pid))
        requests.append(.frontmost(window.pid))
    }

    func unhideApp(pid: pid_t) {
        unhides.append((pid, activePid))
        unhide(pid)
    }

    /// Like kAXWindowsAttribute, doesn't list destroyed or invalid elements.
    func windowsOfApp(pid: pid_t) -> [AXWindow]? {
        if unresponsivePids.contains(pid) { return nil }
        return order.filter { $0.pid == pid && windows[$0]?.valid == true }
    }

    func focusedWindow(pid: pid_t) -> AXWindow? {
        focusedWindowCalls += 1
        if unresponsivePids.contains(pid) { return nil }
        return focusedByPid[pid]
    }

    func windowID(of window: AXWindow) -> UInt32? { windows[window]?.id }

    func isOSWindowAlive(id: UInt32) -> Bool {
        windows.values.contains { $0.id == id }
    }

    /// The simulator sends every event, whether the window is watched or not.
    private(set) var watched: Set<AXWindow> = []

    private final class Observer: WindowObserver {
        unowned let sim: SimBackend
        let observesApp = true
        init(sim: SimBackend) { self.sim = sim }
        func watch(window: AXWindow) -> Bool {
            guard !sim.unresponsivePids.contains(window.pid) else { return false }
            sim.watched.insert(window)
            return true
        }
        func unwatch(window: AXWindow) { sim.watched.remove(window) }
    }

    func observe(pid: pid_t, handler: @escaping (AXEvent) -> Void, ready: @escaping (WindowObserver?) -> Void) {
        requests.append(.register(pid, ready))
    }

    func isOSWindowOnScreen(id: UInt32) -> Bool? {
        stack.first { windows[$0]?.id == id }.map(isOnScreen)
    }
}
