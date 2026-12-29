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
        /// In macOS fullscreen, the frame that the app gives it afterwards.
        var frameAfterNativeFullscreen: CGRect?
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
        /// The display that the app has the window on. The app learns of a move to
        /// another display later.
        var knownDisplay: CGRect?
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
    /// Called when a window in macOS fullscreen shows or goes, as its Space does.
    var onSpaceChange: (() -> Void)?
    private func reportSpaceChange(of pid: pid_t) {
        if windows.contains(where: { $0.key.pid == pid && $0.value.frameAfterNativeFullscreen != nil }) { onSpaceChange?() }
    }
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
        case activate(pid_t, refocused: Bool)
        case rekey(AXWindow)
        case frontmost(pid_t)
        case orderOut(AXWindow, released: Bool)
        case register(pid_t, (WindowObserver?) -> Void)
        case survey(Survey, (Survey) -> Void)
        case close(AXWindow)
        case learnDisplay(AXWindow)
    }
    private var requests: [Request] = []

    var hasUndeferredRequests: Bool {
        !answeringAgain.isEmpty || requests.contains {
            switch $0 {
            case .hide(_, true): return false
            case .show(let pid): return !slowToShow.contains(pid)
            case .register(let pid, _): return !unresponsivePids.contains(pid)
            case .close(let window): return !unresponsivePids.contains(window.pid)
            default: return true
            }
        }
    }

    /// When set, a hide only takes effect at
    /// `settleRequests(includingDeferredHides: true)`, which can be after an
    /// unhide.
    var asyncHides = false

    func settleRequests(includingDeferredHides: Bool = false) {
        deliverAnswers()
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
            case .activate(let pid, let refocused):
                if let window = focusedByPid[pid] { bringToFront([window]) }
                // macOS only reports a change.
                if activePid != pid {
                    pending.append(.appActivated(pid))
                } else if refocused {
                    pending.append(.focusChanged(pid))
                }
                activePid = pid
            case .frontmost(let pid):
                activePid = pid
            case .orderOut(let window, let released):
                if released { vanish(window) } else { windows[window]?.orderedOut = true }
            case .register(let pid, _) where unresponsivePids.contains(pid):
                requests.append(request)
            case .register(_, let ready):
                ready(Observer(sim: self))
            case .close(let window) where unresponsivePids.contains(window.pid):
                requests.append(request)
            case .close(let window):
                close(window)
            case .survey(let survey, let done):
                done(survey)
            case .learnDisplay(let window):
                let shown = windows[window].flatMap { display(of: $0.frame) }
                windows[window]?.knownDisplay = shown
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
        reportSpaceChange(of: pid)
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
        reportSpaceChange(of: pid)
        onShow?()
    }

    private func bringToFront(_ front: [AXWindow]) {
        stack.removeAll(where: front.contains)
        stack.insert(contentsOf: front, at: 0)
    }

    private func isOnScreen(_ window: AXWindow) -> Bool {
        windows[window].map { !$0.hidden && !$0.minimized && !$0.orderedOut && !showing.contains(window.pid) && !onOtherSpace.contains(window) } ?? false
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
    /// whatever workspace its windows are on. It also does when any app hides
    /// while the windows of the frontmost one don't show yet.
    private func promoteAfterHiding(_ pid: pid_t) {
        guard let active = activePid, active == pid || showing.contains(active) else { return }
        promotions += 1
        guard let next = order.first(where: {
            $0.pid != active && (windows[$0].map { !$0.hidden && !$0.minimized } ?? false)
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

    /// Apps whose AX calls time out.
    var unresponsivePids: Set<pid_t> = []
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
                                    id: nextWindowID, knownDisplay: display(of: frame))
        // A hidden app's new window is hidden too.
        if order.contains(where: { $0.pid == pid }), order.allSatisfy({ $0.pid != pid || windows[$0]?.hidden == true }) {
            windows[window]?.hidden = true
        }
        order.append(window)
        stack.insert(window, at: 0)
        if focusedByPid[pid] == nil || popup { focusedByPid[pid] = window }
        return window
    }

    func setTitle(_ title: String, of window: AXWindow) {
        windows[window]?.title = title
        pending.append(.titleChanged(window))
    }

    /// The user (or the app) puts a window in macOS fullscreen on a display, or
    /// takes it out if `display` is nil.
    func setNativeFullscreen(_ window: AXWindow, on display: CGRect?) {
        guard let sim = windows[window], !sim.minimized, (sim.frameAfterNativeFullscreen != nil) != (display != nil) else { return }
        windows[window]?.frameAfterNativeFullscreen = display == nil ? nil : sim.frame
        let frame = display ?? sim.frameAfterNativeFullscreen!
        let shownOn = self.display(of: frame)
        windows[window]?.frame = frame
        windows[window]?.knownDisplay = shownOn
        pending.append(.windowMovedOrResized(window))
    }

    /// Windows on a macOS Space that isn't on screen.
    var onOtherSpace: Set<AXWindow> = []

    func setFrameByApp(_ window: AXWindow, _ frame: CGRect) { move(window, to: frame) }

    /// The windows in macOS fullscreen that shoji set the frame or position of.
    private(set) var nativeFullscreenWrites: [AXWindow] = []

    /// The user (or the app) minimizes a window; AX reports it a moment later.
    func minimize(_ window: AXWindow) {
        guard let sim = windows[window], sim.frameAfterNativeFullscreen == nil else { return }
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
        timeouts = 0
        visibleMoves = 0
        visibleExits = 0
        positionWrites = []
        raises = []
        nativeFullscreenWrites = []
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
        // macOS doesn't move a window in fullscreen.
        guard let sim = windows[window], sim.frame != frame, sim.frameAfterNativeFullscreen == nil else { return }
        if !sim.hidden { countVisibleMove(to: frame) }
        windows[window]?.frame = frame
        if display(of: frame) != sim.knownDisplay { requests.append(.learnDisplay(window)) }
        pending.append(.windowMovedOrResized(window))
    }

    /// The display with the largest part of the frame.
    private func display(of frame: CGRect) -> CGRect? {
        func area(_ display: CGRect) -> CGFloat {
            let part = display.intersection(frame)
            return part.isNull ? 0 : part.width * part.height
        }
        return displays.filter { area($0) > 0 }.max { area($0) < area($1) }
    }

    /// An app can cut a size down to fit the display it has the window on. Here it
    /// always limits the width.
    private func limited(_ rect: CGRect, for sim: SimWindow) -> CGRect {
        guard let known = sim.knownDisplay, display(of: rect) != known else { return rect }
        return CGRect(origin: rect.origin, size: CGSize(width: min(rect.width, known.width), height: rect.height))
    }

    /// The user drags the window. The test sets `isMouseDown`.
    func drag(_ window: AXWindow, to origin: CGPoint) {
        guard let sim = windows[window] else { return }
        move(window, to: CGRect(origin: origin, size: sim.frame.size))
    }

    // MARK: busy apps

    private var busy = BusyApps()
    var onAnswer: (pid_t, [AXWindow]?, MissedCalls) -> Void = { _, _, _ in } {
        // The next run of shoji on this simulator.
        didSet { skipsBusyApps = true }
    }
    func isBusy(pid: pid_t) -> Bool { busy.contains(pid) }
    /// Apps that are too slow for every call except those during `onAnswer`, for
    /// which shoji waits longer.
    var slowPids: Set<pid_t> = []
    private var isCatchingUp = false
    /// In production each one outside `survey` blocks the main thread for the AX
    /// timeout.
    private(set) var timeouts = 0
    /// By app, the calls it still answers before it hangs.
    var callsUntilHang: [pid_t: Int] = [:]

    /// The window's state, or nil if the app doesn't answer.
    private func ask(_ window: AXWindow) -> SimWindow? {
        answers(window.pid) ? windows[window] : nil
    }

    private var skipsBusyApps = true
    func stopSkippingBusyApps() {
        skipsBusyApps = false
        write(busy.pids.compactMap { busy.remove($0) }.flatMap(\.writes.values))
    }

    private func answers(_ pid: pid_t) -> Bool {
        guard skipsBusyApps else { return true }
        if let left = callsUntilHang[pid] {
            callsUntilHang[pid] = left > 0 ? left - 1 : nil
            if left == 0 { unresponsivePids.insert(pid) }
        }
        if unresponsivePids.contains(pid) || slowPids.contains(pid) && !isCatchingUp,
           busy.insert(pid) { timeouts += 1 }
        return !busy.contains(pid)
    }

    private var answeringAgain: Set<pid_t> { busy.pids.subtracting(unresponsivePids) }

    private func deliverAnswers() {
        for pid in answeringAgain {
            guard let missed = busy.remove(pid) else { continue }
            isCatchingUp = true
            onAnswer(pid, windowsOfApp(pid: pid), missed)
            isCatchingUp = false
        }
    }

    // MARK: WindowBackend

    func title(of window: AXWindow) -> String? { ask(window)?.title }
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
        ask(window).flatMap { $0.valid ? kAXWindowRole : nil }
    }
    func isStandardWindow(_ window: AXWindow) -> Bool { ask(window)?.standard ?? false }
    func isResizable(_ window: AXWindow) -> Bool { ask(window)?.resizable ?? false }
    func isTransientPopup(_ window: AXWindow) -> Bool { ask(window)?.popup ?? false }
    func isMinimized(_ window: AXWindow) -> Bool? {
        guard answers(window.pid) else { return nil }
        return windows[window]?.minimized ?? false
    }
    func nativeFullscreen(of window: AXWindow) -> NativeFullscreen? {
        guard answers(window.pid) else { return nil }
        return windows[window].map(Self.nativeFullscreen) ?? .off
    }
    private static func nativeFullscreen(_ sim: SimWindow) -> NativeFullscreen {
        sim.frameAfterNativeFullscreen == nil ? .off : .on(sim.frame)
    }
    func frame(of window: AXWindow) -> CGRect? {
        return busy.frame(of: window) ?? ask(window)?.frame
    }
    func size(of window: AXWindow) -> CGSize? { ask(window)?.frame.size }

    /// Whether `survey` delivers its result at the next `settleRequests`.
    var asyncSurveys = false

    func survey(pids: [pid_t], windows asked: [AXWindow], done: @escaping (Survey) -> Void) {
        var survey = Survey()
        for pid in pids where !unresponsivePids.contains(pid) { survey.windows[pid] = listedWindows(pid) }
        for window in asked {
            // It waits longer than the main thread, and it doesn't make an app busy.
            guard !unresponsivePids.contains(window.pid) else {
                survey.liveness[window] = .unknown
                continue
            }
            survey.liveness[window] = windows[window]?.valid == true ? .alive : .dead
            guard windows[window]?.valid == true else { continue }
            survey.minimized[window] = windows[window]?.minimized
            survey.titles[window] = windows[window]?.title
            survey.nativeFullscreen[window] = windows[window].map(Self.nativeFullscreen)
        }
        if asyncSurveys { requests.append(.survey(survey, done)) } else { done(survey) }
    }

    func write(_ writes: [FrameWrite]) {
        for write in writes {
            switch write {
            case .move(let window, let origin): setPosition(window, origin)
            case .resize(let window, let frame): setFrame(window, frame)
            }
        }
    }

    func setFrame(_ window: AXWindow, _ rect: CGRect) {
        guard answers(window.pid) else {
            busy.missed(.resize(window, to: rect))
            return
        }
        setFrameCalls += 1
        guard let sim = windows[window] else { return }
        if sim.frameAfterNativeFullscreen != nil { nativeFullscreenWrites.append(window) }
        move(window, to: rounded(limited(rect, for: sim), for: sim))
    }

    func setPosition(_ window: AXWindow, _ point: CGPoint) {
        guard answers(window.pid) else {
            busy.missed(.move(window, to: point))
            return
        }
        setPositionCalls += 1
        positionWrites.append(window)
        guard let sim = windows[window] else { return }
        if sim.frameAfterNativeFullscreen != nil { nativeFullscreenWrites.append(window) }
        move(window, to: CGRect(origin: point, size: sim.frame.size))
    }

    func raise(_ window: AXWindow) {
        guard answers(window.pid) else {
            busy.missedRaise(window.pid)
            return
        }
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
        guard windows.keys.contains(where: { $0.pid == window.pid }) else { return }
        focusCalls += 1
        let isBusy = !answers(window.pid)
        busy.missedFocus(window.pid)
        // macOS unhides all of an app's windows when it activates the app.
        unhide(window.pid)
        let refocused = windows[window]?.declinesFocus == false && !isBusy && focusedByPid[window.pid] != window
        if refocused { focusedByPid[window.pid] = window }
        if !ignoresActivation.contains(window.pid) {
            requests.append(.activate(window.pid, refocused: refocused))
        } else if refocused, activePid == window.pid {
            pending.append(.focusChanged(window.pid))
        }
    }

    /// Whether `close` works like `closeSlowly`.
    var closesSlowly = false

    func close(_ window: AXWindow) {
        guard windows[window] != nil else { return }
        if unresponsivePids.contains(window.pid) {
            requests.append(.close(window))
            return
        }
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
        guard answers(window.pid) else {
            busy.missedUnminimize(window)
            return
        }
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
        requests.append(.activate(pid, refocused: false))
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
        answers(pid) ? listedWindows(pid) : nil
    }

    private func listedWindows(_ pid: pid_t) -> [AXWindow] {
        order.filter { $0.pid == pid && windows[$0]?.valid == true }
    }

    func focusedWindow(pid: pid_t) -> AXWindow? {
        focusedWindowCalls += 1
        guard answers(pid) else { return nil }
        // When its focused window closes, the app focuses its next one.
        if let focused = focusedByPid[pid], windows[focused]?.valid != true {
            focusedByPid[pid] = stack.first { $0.pid == pid && windows[$0]?.valid == true }
        }
        return focusedByPid[pid]
    }

    func windowID(of window: AXWindow) -> UInt32? { ask(window)?.id }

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
            guard !sim.unresponsivePids.contains(window.pid) else {
                sim.timeouts += 1
                return false
            }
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
