import AppKit

// MARK: - The window manager: glue between hotkeys, AX events, tree, layout.
//
// Window operations go through `backend`, and deferred work through `enqueue`
// and `scheduleAfter`, so the selftest can run this code on a simulated system.

final class WindowManager {
    private(set) var config: Config
    private let configPath: String
    let backend: WindowBackend

    var enqueue: (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }
    var scheduleAfter: (TimeInterval, @escaping () -> Void) -> Void = { delay, block in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { Profiler.span("timer") { block() } }
    }
    /// Calls the tick at 60 Hz until the returned function is called.
    var startFrameClock: (@escaping () -> Void) -> () -> Void = { tick in
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in tick() }
        RunLoop.main.add(timer, forMode: .common)
        return timer.invalidate
    }

    private var workspaces: [Workspace] = []
    /// Displays, left to right then top to bottom.
    private(set) var outputs: [Output] = []
    private var focusedOutput: Output
    private var current: Workspace { focusedOutput.visible }
    private var previousWorkspaceName: String?
    /// Called with the name of the focused display's workspace when it changes.
    var onWorkspaceChange: (String) -> Void = { _ in }
    private var reportedWorkspaceName: String?
    var screens: () -> [ScreenInfo]
    private var parkCorner: CGPoint
    /// The `screens()` result that `outputs` was last built from.
    private var knownScreens: [ScreenInfo]

    private var nodes: [AXWindow: WindowNode] = [:]
    /// The frame the layout last assigned to each window (the target, for a
    /// window in motion). Layout compares against this, not the app's frame;
    /// apps round their frames.
    private var assignedFrames: [AXWindow: CGRect] = [:]
    /// Windows that are parked or belong to a hidden app.
    private var hiddenWindows: Set<AXWindow> = []
    private var hiddenApps: Set<pid_t> = [] {
        didSet { for pid in oldValue.subtracting(hiddenApps) { lastUnhidden[pid] = now() } }
    }
    private var lastUnhidden: [pid_t: Date] = [:]
    /// Apps whose off-workspace windows are parked because the app isn't hidden.
    private var refusedHide: Set<pid_t> = []
    /// Apps whose hide has failed before. `retire` parks their windows at once
    /// rather than wait for `verifyHidden`; a hide that works clears the pid.
    private var hideResistant: Set<pid_t> = []
    var loadResistantNames: () -> Set<String> = { HideResistanceStore.load() }
    var saveResistantNames: (Set<String>) -> Void = { HideResistanceStore.save($0) }
    /// `hideResistant` by app name, saved across runs.
    private lazy var resistantNames: Set<String> = loadResistantNames()

    private var observers: [pid_t: WindowObserver] = [:]
    /// Empty until `start`, so tests don't manage the machine's apps.
    var managedAppPids: () -> [pid_t] = { [] }
    /// Apps that shoji has tried to observe.
    private var seenApps: Set<pid_t> = []
    private let hotkeys = HotkeyManager()
    private let titleBars = TitleBarManager()
    private let renamePrompt = RenamePrompt()
    private var relayoutScheduled = false
    private var sweepTimer: Timer?
    private let barsEnabled: Bool

    init(config: Config, configPath: String,
         backend: WindowBackend = AXBackend(), barsEnabled: Bool = true,
         screens: @escaping () -> [ScreenInfo] = currentScreens) {
        self.config = config
        self.configPath = configPath
        self.backend = backend
        self.barsEnabled = barsEnabled
        self.screens = screens
        var infos = screens()
        if infos.isEmpty {
            infos = [ScreenInfo(id: 0, name: "Main", frame: CGRect(x: 0, y: 25, width: 1440, height: 875),
                                full: CGRect(x: 0, y: 0, width: 1440, height: 900))]
        }
        let outputs = infos.map { info in
            Output(info, visible: Workspace(name: "", layout: config.defaultLayout))
        }.sorted(by: Output.isBefore)
        var names: [String] = []
        for output in outputs {
            let name = Self.firstWorkspaceName(for: output, config: config, outputs: outputs, taken: names)
            names.append(name)
            output.visible = Workspace(name: name, layout: config.defaultLayout)
            output.visible.output = output
        }
        self.outputs = outputs
        self.workspaces = outputs.map(\.visible).sorted { $0.sortKey < $1.sortKey }
        self.focusedOutput = self.outputs[0]
        self.parkCorner = hiddenCornerPoint(for: infos)
        self.knownScreens = infos
        backend.onAnswer = { [weak self] pid, windows, missed in
            self?.appAnswered(pid, windows: windows, missed: missed)
        }
    }

    /// Test hook.
    var currentWorkspace: Workspace { current }
    var windowCountForTests: Int { nodes.count }
    var focusedOutputForTests: Output { focusedOutput }
    var visibleWorkspacesForTests: [Workspace] { visibleWorkspaces }
    var parkPointForTests: CGPoint { parkCorner }
    var barCountForTests: Int { shownBars.count }

    // MARK: - Startup

    func start() {
        hotkeys.bindings = config.bindings
        hotkeys.handler = { [weak self] command in self?.handle(command) }
        hotkeys.appSwitcherHandler = { [weak self] phase in self?.appSwitcher(phase) }
        if !hotkeys.start() {
            log("failed to create event tap; check Accessibility permission")
        }

        titleBars.onClickNode = { [weak self] node in
            guard let self else { return }
            if let leaf = focusedLeaf(of: node) { self.focus(node: leaf) }
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        func on(_ name: Notification.Name, from center: NotificationCenter = workspaceCenter,
                _ body: @escaping (WindowManager, Notification) -> Void) {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                if let self { body(self, note) }
            }
        }
        on(NSWorkspace.didLaunchApplicationNotification) { wm, note in
            if let app = note.runningApplication { wm.appLaunched(app) }
        }
        on(NSWorkspace.didTerminateApplicationNotification) { wm, note in
            if let app = note.runningApplication { wm.appTerminated(app.processIdentifier) }
        }
        on(NSWorkspace.didActivateApplicationNotification) { wm, note in
            if let app = note.runningApplication { wm.focusChanged(pid: app.processIdentifier, activated: true) }
        }
        on(NSWorkspace.didWakeNotification) { wm, _ in wm.systemDidWake("system wake") }
        on(NSWorkspace.screensDidWakeNotification) { wm, _ in wm.systemDidWake("displays wake") }
        on(NSWorkspace.activeSpaceDidChangeNotification) { wm, _ in wm.activeSpaceChanged() }
        on(NSApplication.didChangeScreenParametersNotification, from: .default) { wm, _ in wm.screensChanged() }
        // Unlock has no NSWorkspace notification; it's a distributed one.
        on(Quarantine.screenUnlocked, from: DistributedNotificationCenter.default()) { wm, _ in
            wm.systemDidWake("screen unlock")
        }

        managedAppPids = { [weak self] in
            guard let self else { return [] }
            return NSWorkspace.shared.runningApplications
                .filter { self.shouldManage(app: $0) }.map(\.processIdentifier)
        }
        saveSession = { SessionStore.save($0) }
        let pids = managedAppPids()
        var restored = 0
        if let session = restoreSession ? SessionStore.load() : nil {
            // An app can stop being a regular app after shoji manages its window,
            // so also observe each saved pid whose launch time still matches.
            let saved = Set(session.windows.filter { backend.launchTime(pid: $0.pid) == $0.launched }
                .map(\.pid))
            let all = pids + saved.subtracting(pids).sorted()
            for pid in all { observe(pid: pid) }
            restored = restore(session, pids: all)
            if restored > 0 {
                log("restored \(restored) window(s) on \(workspaces.count) workspace(s) from the last session")
            }
        }
        for pid in pids {
            observe(pid: pid)
            adoptWindows(of: pid)
        }

        for command in config.startupCommands { runShellCommand(command) }

        // The sweep adopts windows created before their app's observer was
        // registered, and drops windows of apps that exited without a notification.
        sweepTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.sweep()
        }

        if restored > 0 {
            scheduleRelayout()
        } else if let first = current.focusedWindow {
            focus(node: first)
        } else {
            applyLayout()
        }
        AXTimeouts.set(AXTimeouts.whileRunning)
        log("managing \(nodes.count) windows across \(workspaces.count) workspace(s) on \(outputs.count) output(s)")
    }

    private func shouldManage(app: NSRunningApplication) -> Bool {
        app.activationPolicy == .regular
            && app.processIdentifier != ProcessInfo.processInfo.processIdentifier
    }

    /// Apps that haven't answered the registration for AX notifications yet.
    private var registering: Set<pid_t> = []

    /// Also adopts the app's windows, once the app answers. If it doesn't,
    /// `adoptLateApps` calls this again.
    private func observe(pid: pid_t) {
        guard observers[pid] == nil, registering.insert(pid).inserted else { return }
        seenApps.insert(pid)
        backend.observe(pid: pid, handler: { [weak self] event in self?.handleAX(event) }) { [weak self] observer in
            guard let self, self.registering.remove(pid) != nil else { return }
            if let observer {
                if !observer.observesApp {
                    log("\(self.backend.appName(pid: pid) ?? "pid \(pid)") doesn't send window or focus"
                        + " notifications; the sweep finds its new windows")
                }
                self.observers[pid] = observer
                for window in self.windows(of: pid) { self.watch(window) }
            } else {
                debugLog("observe: pid \(pid) didn't answer")
            }
            let sawEveryWindow = self.adoptWindows(of: pid)
            // `focusChanged` waited for the app to answer.
            if self.reportedActive == pid {
                self.focusChanged(pid: pid, attempt: 1, activated: true)
            } else {
                self.followMissedFocus()
            }
            guard !sawEveryWindow else { return }
            self.scheduleAfter(0.5) { [weak self] in
                self?.adoptWindows(of: pid)
                self?.followMissedFocus()
            }
        }
    }

    /// A busy app answers again. While it was busy, shoji couldn't read its
    /// windows or raise and focus them.
    private func appAnswered(_ pid: pid_t, windows listed: [AXWindow]?, missed: MissedCalls) {
        // The app can have replaced a window's element, so call the node's.
        // It can have gone fullscreen since.
        for window in missed.writes.keys {
            guard let node = nodes[window], let state = backend.nativeFullscreen(of: window) else { continue }
            let display = self.display(of: state)
            if display != node.nativeFullscreenDisplay { nativeFullscreenChanged(node, to: display) }
        }
        let writes = missed.writes.values.map { (node: nodes[$0.window], write: $0) }
            .filter { $0.node?.nativeFullscreenDisplay == nil }
        let unminimized = missed.unminimized.compactMap { nodes[$0] }
        // After wake, `reconcileAfterWake` does the rest.
        if !isSettling { _ = adopt(listed, of: pid) }
        backend.write(writes.map { node, write in node.map { write.with($0.window) } ?? write })
        for node in unminimized { backend.unminimize(node.window) }
        guard !isSettling else {
            focusRetries[pid] = nil
            return
        }
        for window in windows(of: pid) where unwatched.contains(window) { watch(window) }
        // The Dock can still have a window that was just unminimized.
        let justUnminimized = Set(unminimized.map(\.window))
        let before = nodes.filter { !justUnminimized.contains($0.key) }.mapValues(ReadState.init)
        backend.survey(pids: [], windows: windows(of: pid)) { [weak self] survey in
            self?.update(from: survey, before: before)
        }
        // `park` leaves a floating window where it is if it can't read the frame.
        if !hiddenApps.contains(pid), heldHides[pid] == nil {
            for window in windows(of: pid) where hiddenWindows.contains(window) {
                if let node = nodes[window], node.parent == nil, node.stashedFrame == nil { park(window) }
            }
        }
        if missed.focus, let here = current.focusedWindow?.window, here.pid == pid,
           backend.frontmostPid() == pid {
            // The app's focused window is from before the request.
            focusRetries[pid] = nil
            requestFocus(here)
        } else if let retry = focusRetries[pid], !retry.activated || reportedActive == pid {
            retryFocus(pid)
        } else {
            focusRetries[pid] = nil
            followMissedFocus()
        }
        parkIfEscaped(pid)
        // Now and not in a scheduled relayout, because the backend waits longer
        // for a slow app during this call.
        if missed.raise || missed.focus { lastRaised.removeAll() }
        if !isMouseDown() { adoptDroppedFloats() }
        for node in windows(of: pid).compactMap({ nodes[$0] }) where node.parent == nil && !node.wasDragged {
            if let ws = workspace(of: node) {
                moveFloating(node, to: output(of: ws))
            }
        }
        applyLayout()
        checkSizes(windows(of: pid).compactMap { nodes[$0] }.filter(canCheckSize))
        // `raiseOnceShown` didn't wait for it while it was busy.
        if lateToShow.remove(pid) != nil {
            appearing.insert(pid)
            raiseOnceShown()
        }
    }

    /// What shoji has recorded about a window that a survey reads too.
    private struct ReadState {
        let minimized: Bool
        let nativeFullscreenDisplay: UInt32?
        init(_ node: WindowNode) {
            minimized = node.minimized
            nativeFullscreenDisplay = node.nativeFullscreenDisplay
        }
    }

    /// Records the state of the windows in the survey. Returns how many minimized
    /// and fullscreen states were wrong. `before` is what shoji had recorded before
    /// the survey; something else can have changed it since.
    @discardableResult
    private func update(from survey: Survey, before: [AXWindow: ReadState]) -> (minimized: Int, fullscreen: Int) {
        var corrected = (minimized: 0, fullscreen: 0)
        for (window, node) in nodes {
            if let title = survey.titles[window] { retitle(node, title) }
            guard let before = before[window] else { continue }
            if let minimized = survey.minimized[window], node.minimized == before.minimized,
               node.minimized != minimized {
                corrected.minimized += 1
                minimizeChanged(node, to: minimized)
            }
            if let fullscreen = survey.nativeFullscreen[window],
               node.nativeFullscreenDisplay == before.nativeFullscreenDisplay {
                let display = self.display(of: fullscreen)
                guard display != node.nativeFullscreenDisplay else { continue }
                corrected.fullscreen += 1
                nativeFullscreenChanged(node, to: display)
            }
        }
        return corrected
    }

    /// Windows whose app was too busy to register shoji for their events. The
    /// sweep registers again.
    private var unwatched: Set<AXWindow> = []

    private func watch(_ window: AXWindow) {
        guard let observer = observers[window.pid] else { return }
        if !backend.isBusy(pid: window.pid), observer.watch(window: window) {
            unwatched.remove(window)
        } else {
            unwatched.insert(window)
        }
    }

    /// Adopt the app's unmanaged windows in the app's order. Each new tile
    /// goes after the last one adopted here. Returns false if the app has no
    /// windows or it left one out; the app may still be creating it.
    @discardableResult
    func adoptWindows(of pid: pid_t) -> Bool {
        adopt(backend.windowsOfApp(pid: pid), of: pid)
    }

    private func adopt(_ windows: [AXWindow]?, of pid: pid_t) -> Bool {
        var previous: WindowNode?
        debugLog("adopt: pid \(pid) (\(backend.appName(pid: pid) ?? "?")) lists"
                 + " \(windows.map { "\($0.count) window(s)" } ?? "no answer")")
        // If the list couldn't be read, the next sweep reads it again.
        for window in windows ?? [] {
            let node = manage(window: window, focusIt: false, after: previous)
            // `manage` inserts next to `after`, so it must be tiled on this workspace.
            if let node, node.parent != nil, workspace(of: node) === current {
                previous = node
            }
        }
        guard let windows, !windows.isEmpty else { return false }
        return windows.allSatisfy { nodes[$0] != nil }
    }

    // MARK: - Managing windows

    private var nodesByWindowID: [UInt32: WindowNode] = [:]

    private struct RememberedPlacement {
        let pid: pid_t
        let workspaceName: String
        let floating: Bool
        /// The tiled leaf it was after; nil if it was the first leaf.
        let afterWindowID: UInt32?
        let weight: CGFloat
    }
    /// By window ID, where a window was when shoji unmanaged it, or where the
    /// saved session had it if `restore` didn't find it. `manage` puts the
    /// window back there if it appears. A CGWindowID is never reused for
    /// another window.
    private var evictedPlacements: [UInt32: RememberedPlacement] = [:]
    private var evictedPlacementOrder: [UInt32] = []
    private let evictedPlacementCap = 128
    /// Sweeps since the window last read as alive in which AX read it as closed
    /// and the window server didn't confirm it, or AX timed out on a window
    /// with no ID. These reads fail for busy apps and after the Mac wakes.
    private var invalidStrikes: [AXWindow: Int] = [:]

    @discardableResult
    func manage(window: AXWindow, focusIt: Bool, after: WindowNode? = nil) -> WindowNode? {
        guard nodes[window] == nil, isManageable(window) else { return nil }

        // Same OS window, new AX element: rebind the node in place. The app
        // made this change, not the user, so don't switch workspaces for it.
        let windowID = backend.windowID(of: window)
        if let id = windowID, let node = nodesByWindowID[id], node.window != window {
            rebind(node: node, to: window)
            if workspace(of: node) === current,
               backend.focusedWindow(pid: window.pid) == window {
                focus(node: node)
            } else {
                scheduleRelayout()
            }
            return node
        }

        guard hasUsableSize(window) else { return nil }
        let canTile = backend.isStandardWindow(window) && backend.isResizable(window)
        guard let node = makeNode(for: window, id: windowID) else { return nil }

        // A window with a remembered placement is back: put it where it was,
        // not on the current workspace.
        if let id = windowID, let placement = evictedPlacements[id], placement.pid == window.pid {
            let target = workspaceNamed(placement.workspaceName)
            evictedPlacements[id] = nil
            evictedPlacementOrder.removeAll { $0 == id }
            if placement.floating {
                target.floating.append(node)
            } else if let anchor = placement.afterWindowID.flatMap({ afterID in
                allLeaves(of: target.root).first { $0.windowID == afterID }
            }) {
                insertIntoTree(node, workspace: target, after: anchor, weight: placement.weight)
            } else {
                target.root.insert(node, at: 0, weight: placement.weight)
            }
            debugLog("manage: restoring \(describe(node)) to its old ws \(target.name)"
                     + (placement.floating ? " as FLOATING" : ""))
            // `focusIt` only means it's its app's focused window, so only
            // follow it to another workspace if the app is frontmost.
            if focusIt, !isSettling,
               target === current || backend.frontmostPid() == window.pid {
                focus(node: node)
            } else if isVisible(target) {
                raiseAgain()
            } else {
                if target.focusedWindow == nil { target.recordFocus(node) }
                park(window)
                retireIfOffScreen(pid: window.pid)
                scheduleRelayout()
            }
            return node
        }

        let ruleFloats = config.floatingRules.contains {
            $0.matches(app: node.appName, title: node.lastKnownTitle)
        }
        if !ruleFloats && canTile {
            insertIntoTree(node, workspace: current, after: after)
        } else {
            current.floating.append(node)
        }
        debugLog("manage: \(describe(node)) as \(node.parent != nil ? "tiled" : "FLOATING\(ruleFloats ? " (for_window rule)" : "")") on ws \(current.name), focusIt=\(focusIt)")
        // A new window opens in front, maybe in an inactive tab.
        raiseAgain()
        if focusIt { focus(node: node) }
        return node
    }

    private func isManageable(_ window: AXWindow) -> Bool {
        let role = backend.role(of: window)
        guard role == kAXWindowRole else {
            debugLog("manage: ignoring pid \(window.pid) element with role \(role ?? "unreadable")")
            return false
        }
        guard !backend.isTransientPopup(window) else {
            debugLog("manage: ignoring transient popup from pid \(window.pid)"
                     + " ('\(backend.title(of: window) ?? "")')")
            return false
        }
        return true
    }

    private func hasUsableSize(_ window: AXWindow) -> Bool {
        if let size = backend.size(of: window), size.width > 30, size.height > 30 { return true }
        debugLog("manage: rejecting pid \(window.pid) window '\(backend.title(of: window) ?? "?")'; size unreadable or tiny")
        return false
    }

    /// The caller must put the node on a workspace. nil if the app is busy, since
    /// what shoji read about the window can then be wrong; `appAnswered` adopts it.
    private func makeNode(for window: AXWindow, id windowID: UInt32?) -> WindowNode? {
        let title = backend.title(of: window)
        guard let minimized = backend.isMinimized(window), let fullscreen = backend.nativeFullscreen(of: window),
              !backend.isBusy(pid: window.pid) else { return nil }
        let node = WindowNode(window: window)
        if outputs.count == 1 { node.displayID = outputs[0].id }
        node.windowID = windowID
        if let id = windowID { nodesByWindowID[id] = node }
        node.lastKnownTitle = title ?? ""
        node.appName = backend.appName(pid: window.pid) ?? ""
        node.minimized = minimized
        node.nativeFullscreenDisplay = display(of: fullscreen)
        nodes[window] = node
        watch(window)
        return node
    }

    /// Whether the app's AX window list contains a window with this ID.
    /// nil if the list, or the ID of any window in it, couldn't be read. The
    /// caller must then keep the window and retry; these reads often time out
    /// after the Mac wakes from sleep.
    private func appStillExposes(windowID id: UInt32, pid: pid_t) -> Bool? {
        guard let list = backend.windowsOfApp(pid: pid) else { return nil }
        var sawEveryID = true
        for other in list {
            if let otherID = backend.windowID(of: other) {
                if otherID == id { return true }
            } else {
                sawEveryID = false
            }
        }
        return sawEveryID ? false : nil
    }

    private func rebind(node: WindowNode, to window: AXWindow) {
        let old = node.window
        nodes[old] = nil
        assignedFrames[window] = assignedFrames.removeValue(forKey: old)
        motions[window] = motions.removeValue(forKey: old)
        temporarilyParked[window] = temporarilyParked.removeValue(forKey: old)
        invalidStrikes[old] = nil
        if hiddenWindows.remove(old) != nil { hiddenWindows.insert(window) }
        if lastTiled.remove(old) != nil { lastTiled.insert(window) }
        observers[old.pid]?.unwatch(window: old)
        unwatched.remove(old)
        node.rebind(to: window)
        nodes[window] = node
        watch(window)
        node.lastKnownTitle = backend.title(of: window) ?? node.lastKnownTitle
        log("rebound churned AX element for '\(node.displayTitle)' (pid \(window.pid))")
    }

    private func insertIntoTree(_ node: WindowNode, workspace: Workspace,
                                after: WindowNode? = nil, weight: CGFloat? = nil) {
        let anchor = after ?? focusedLeaf(of: workspace.root)
        if let anchor, let parent = anchor.parent {
            let index = (parent.index(of: anchor) ?? parent.children.count - 1) + 1
            parent.insert(node, at: index, weight: weight)
        } else {
            workspace.root.insert(node, weight: weight)
        }
    }

    private func unmanage(window: AXWindow) {
        guard let node = nodes[window] else { return }
        debugLog("unmanage: \(describe(node))")
        nodes[window] = nil
        cancelMotion(window)
        assignedFrames[window] = nil
        temporarilyParked[window] = nil
        hiddenWindows.remove(window)
        invalidStrikes[window] = nil
        if let id = node.windowID, nodesByWindowID[id] === node {
            nodesByWindowID[id] = nil
        }
        observers[window.pid]?.unwatch(window: window)
        unwatched.remove(window)

        guard let workspace = workspace(of: node) else { return }
        if let id = node.windowID {
            rememberPlacement(of: node, id: id, in: workspace)
        }
        let wasFocused = workspace.focusedWindow === node

        workspace.remove(node)
        if workspace.fullscreen === node { workspace.fullscreen = nil }

        if !isVisible(workspace), workspace.isEmpty {
            workspaces.removeAll { $0 === workspace }
        }

        if workspace === current {
            if wasFocused, let next = workspace.focusedWindow {
                focus(node: next)
            } else {
                if wasFocused {
                    // Focus Finder, or macOS activates another app, maybe one
                    // with parked windows. The closed window's app may then
                    // focus another of its windows.
                    requestFallbackFocus()
                    expectedFallout.insert(window.pid)
                }
                scheduleRelayout()
            }
        } else if isVisible(workspace) {
            scheduleRelayout()
        }

        // Focus moved first, so macOS doesn't pick the next frontmost app.
        retireIfOffScreen(pid: window.pid)
        if !managesWindows(of: window.pid) { heldHides[window.pid] = nil }
    }

    /// Delays between the checks in `unmanageOnceClosed`, 0.5 s in total.
    private static let closeCheckDelays =
        Array(repeating: 0.01, count: 10) + Array(repeating: 0.1, count: 4)

    /// False if the window is minimized or its app is hidden or was just
    /// unhidden. Doesn't detect a window on another Space.
    private func isExpectedOnScreen(_ window: AXWindow) -> Bool {
        guard let node = nodes[window], isShown(window), !node.minimized,
              !hiddenApps.contains(window.pid) else { return false }
        return lastUnhidden[window.pid].map { now().timeIntervalSince($0) > 1 } ?? true
    }

    /// Call it when the window's AX element is destroyed. An app that replaces
    /// the element of an open window destroys the old one too. A closed window
    /// can still be on screen then, and the window server can list its ID long
    /// after that (a native tab).
    private func unmanageOnceClosed(_ window: AXWindow, wasOnScreen: Bool,
                                    delays: ArraySlice<Double> = closeCheckDelays[...]) {
        guard let node = nodes[window] else { return }
        guard let id = node.windowID, backend.isOSWindowAlive(id: id) else {
            unmanage(window: window)
            return
        }
        func checkAgain(after delay: Double, wasOnScreen: Bool, delays: ArraySlice<Double>) {
            scheduleAfter(delay) { [weak self] in
                self?.unmanageOnceClosed(window, wasOnScreen: wasOnScreen, delays: delays)
            }
        }
        // An open window can be off screen too (minimized, just unhidden, on
        // another Space), so only one that was on screen before is closed.
        let onScreen = backend.isOSWindowOnScreen(id: id) == true
        if onScreen || !wasOnScreen, let delay = delays.first {
            checkAgain(after: delay, wasOnScreen: onScreen, delays: delays.dropFirst())
            return
        }
        guard !isSettling else { return }
        if appStillExposes(windowID: id, pid: window.pid) == false {
            debugLog("destroyed: \(describe(node)) is closed; unmanaging")
            unmanage(window: window)
        } else if !delays.isEmpty {
            checkAgain(after: 0.5, wasOnScreen: false, delays: [])
        }
    }

    private func windows(of pid: pid_t) -> [AXWindow] { nodes.keys.filter { $0.pid == pid } }
    private func managesWindows(of pid: pid_t) -> Bool { nodes.keys.contains { $0.pid == pid } }

    private func workspace(of node: WindowNode) -> Workspace? {
        workspaces.first { $0.root === node.root || $0.floating.contains(where: { $0 === node }) }
    }

    private func rememberPlacement(of node: WindowNode, id: UInt32, in workspace: Workspace) {
        let leaves = allLeaves(of: workspace.root)
        var after: UInt32?
        if let i = leaves.firstIndex(where: { $0 === node }), i > 0 {
            after = leaves[i - 1].windowID
        }
        remember(RememberedPlacement(pid: node.window.pid, workspaceName: workspace.name,
                                     floating: node.parent == nil, afterWindowID: after,
                                     weight: node.weight), for: id)
    }

    private func remember(_ placement: RememberedPlacement, for id: UInt32) {
        evictedPlacements[id] = placement
        evictedPlacementOrder.removeAll { $0 == id }
        evictedPlacementOrder.append(id)
        if evictedPlacementOrder.count > evictedPlacementCap {
            evictedPlacements[evictedPlacementOrder.removeFirst()] = nil
        }
    }

    // MARK: - Session

    /// False for `shoji --fresh`.
    var restoreSession = true
    var saveSession: ((SessionState) -> Void)?
    private var lastSavedSession: SessionState?

    func sessionSnapshot() -> SessionState {
        func savedWindow(_ node: WindowNode) -> SavedWindow? {
            guard let id = node.windowID,
                  let launched = backend.launchTime(pid: node.window.pid) else { return nil }
            return SavedWindow(id: id, pid: node.window.pid, launched: launched, app: node.appName,
                               customTitle: node.customTitle, stashedFrame: node.stashedFrame,
                               preFullscreenFrame: node.preFullscreenFrame)
        }
        func savedNode(_ node: Node) -> SavedNode? {
            let weight = node.weight == 1 ? nil : node.weight
            if let window = node as? WindowNode {
                return savedWindow(window).map { SavedNode(window: $0, weight: weight) }
            }
            guard let container = node as? ContainerNode else { return nil }
            var children: [SavedNode] = []
            var focused: Int?
            for child in container.children {
                guard let entry = savedNode(child) else { continue }
                if child === container.focusedChild { focused = children.count }
                children.append(entry)
            }
            return SavedNode(layout: container.layout.rawValue, children: children, focused: focused,
                             weight: weight)
        }
        return SessionState(
            outputs: outputs.map { SavedOutput(id: $0.id, name: $0.name, visible: $0.visible.name) },
            focusedOutput: focusedOutput.id,
            previousWorkspace: previousWorkspaceName,
            workspaces: workspaces.map { ws in
                SavedWorkspace(name: ws.name, output: ws.output?.id,
                               root: savedNode(ws.root) ?? SavedNode(layout: ws.root.layout.rawValue, children: []),
                               floating: ws.floating.compactMap(savedWindow),
                               fullscreen: ws.fullscreen?.windowID,
                               focusedFloating: ws.focusedFloating?.windowID,
                               floatingHasFocus: ws.floatingHasFocus)
            })
    }

    private func saveSessionIfChanged() {
        guard let saveSession else { return }
        let state = sessionSnapshot()
        guard state != lastSavedSession else { return }
        lastSavedSession = state
        saveSession(state)
    }

    /// Put each window of the session back on its workspace, and return the
    /// number found; if 0, no workspace changed. `manage` puts a window that
    /// isn't found on its workspace if it appears later. The caller must adopt
    /// the windows that aren't in the session.
    @discardableResult
    func restore(_ session: SessionState, pids: [pid_t]) -> Int {
        var live: [UInt32: AXWindow] = [:]
        for pid in pids {
            for window in backend.windowsOfApp(pid: pid) ?? [] {
                if let id = backend.windowID(of: window) { live[id] = window }
            }
        }
        var count = 0
        /// Skips `manage`'s role and size checks; shoji may have made the window small.
        func node(for saved: SavedWindow) -> WindowNode? {
            guard let window = live[saved.id], window.pid == saved.pid,
                  backend.launchTime(pid: saved.pid) == saved.launched,
                  nodes[window] == nil else { return nil }
            guard let node = makeNode(for: window, id: saved.id) else { return nil }
            node.customTitle = saved.customTitle
            node.preFullscreenFrame = saved.preFullscreenFrame
            count += 1
            return node
        }
        /// nil if its layout is unknown or no window in it was found. The
        /// caller sets the result's weight to `saved.weight`.
        func build(_ saved: SavedNode) -> Node? {
            if let window = saved.window { return node(for: window) }
            guard let layout = saved.layout.flatMap(LayoutKind.init(rawValue:)) else { return nil }
            let container = ContainerNode(layout: layout)
            fill(container, from: saved)
            if container.children.isEmpty { return nil }
            if container.children.count == 1, layout.isSplit, (saved.children?.count ?? 0) > 1 {
                let only = container.children[0]
                container.remove(only)
                return only
            }
            return container
        }
        func fill(_ container: ContainerNode, from saved: SavedNode) {
            var focused: Node?
            for (index, child) in (saved.children ?? []).enumerated() {
                guard let built = build(child) else { continue }
                container.insert(built, weight: child.weight ?? 1)
                if index == saved.focused { focused = built }
            }
            if let focused { container.markFocused(focused) }
        }
        func output(forSaved id: UInt32?) -> Output {
            if let same = outputs.first(where: { $0.id == id }) { return same }
            let name = session.outputs.first { $0.id == id }?.name
            return outputs.first { $0.name == name } ?? outputs[0]
        }

        var restored: [Workspace] = []
        for saved in session.workspaces where !restored.contains(where: { $0.name == saved.name }) {
            let layout = saved.root.layout.flatMap(LayoutKind.init(rawValue:)) ?? config.defaultLayout
            let ws = Workspace(name: saved.name, layout: layout)
            fill(ws.root, from: saved.root)
            if ws.root.children.count < (saved.root.children?.count ?? 0) {
                cleanupTree(startingAt: ws.root, root: ws.root)
            }
            for entry in saved.floating {
                guard let node = node(for: entry) else { continue }
                ws.floating.append(node)
                // After a crash, a parked floating window is in the corner, or goes
                // there when it leaves macOS fullscreen. The user can't have moved
                // the window of a hidden app since.
                if let stashed = entry.stashedFrame,
                   node.nativeFullscreenDisplay != nil || backend.isAppHidden(pid: node.window.pid)
                    || backend.frame(of: node.window)?.origin == parkCorner {
                    node.stashedFrame = stashed
                    hiddenWindows.insert(node.window)
                }
            }
            if let id = saved.fullscreen { ws.fullscreen = ws.allWindows.first { $0.windowID == id } }
            if let id = saved.focusedFloating, let node = ws.floating.first(where: { $0.windowID == id }) {
                ws.focusedFloating = node
                ws.floatingHasFocus = saved.floatingHasFocus
            }
            ws.output = output(forSaved: saved.output)
            restored.append(ws)
        }
        rememberMissingWindows(of: session)
        guard count > 0 else { return 0 }

        var shown: [(Output, Workspace?)] = []
        for out in outputs {
            let was = session.outputs.first { $0.id == out.id } ?? session.outputs.first { $0.name == out.name }
            let own = restored.filter { $0.output === out }
            shown.append((out, own.first { $0.name == was?.visible } ?? own.first { !$0.isEmpty }))
        }
        workspaces = restored.filter { ws in !ws.isEmpty || shown.contains { $0.1 === ws } }
            .sorted { $0.sortKey < $1.sortKey }
        for (out, ws) in shown {
            let ws = ws ?? makeWorkspace(on: out)
            out.visible = ws
            ws.output = out
        }
        focusedOutput = output(forSaved: session.focusedOutput)
        previousWorkspaceName = session.previousWorkspace

        // After a clean exit every app is visible. After a crash, the apps of
        // other workspaces are hidden and their parked windows are in the corner.
        hiddenWindows.formUnion(Set(nodes.keys).subtracting(windowsOnScreen))
        for pid in Set(nodes.keys.map(\.pid)).sorted() {
            if backend.isAppHidden(pid: pid) {
                hiddenApps.insert(pid)
            } else if hasVisibleWindows(pid) {
                parkWindowsOffScreen(of: pid)
            } else {
                retire(pid: pid)
            }
        }
        applyLayout()
        requestFocusOnCurrentWorkspace()
        return count
    }

    /// Covers the session's windows that `restore` didn't find, except those
    /// whose pid belongs to another process now.
    private func rememberMissingWindows(of session: SessionState) {
        func rememberIfMissing(_ window: SavedWindow, on workspace: SavedWorkspace, floating: Bool,
                               after: UInt32? = nil, weight: CGFloat = 1) {
            guard nodesByWindowID[window.id] == nil,
                  backend.launchTime(pid: window.pid) == window.launched else { return }
            remember(RememberedPlacement(pid: window.pid, workspaceName: workspace.name, floating: floating,
                                         afterWindowID: after, weight: weight), for: window.id)
        }
        for workspace in session.workspaces {
            var previous: UInt32?
            for leaf in workspace.root.leafNodes {
                guard let window = leaf.window else { continue }
                rememberIfMissing(window, on: workspace, floating: false, after: previous, weight: leaf.weight ?? 1)
                previous = window.id
            }
            for window in workspace.floating { rememberIfMissing(window, on: workspace, floating: true) }
        }
    }

    // MARK: - AX events

    func handleAX(_ event: AXEvent) {
        Profiler.span("event:\(event.kind)") { handleAXNow(event) }
    }

    private func handleAXNow(_ event: AXEvent) {
        switch event {
        case .windowCreated(let window):
            // Apps create invisible helper windows, so only focus a new window
            // if the app reports it focused. A window the user opened also
            // gets a focus event.
            manage(window: window,
                   focusIt: backend.focusedWindow(pid: window.pid) == window)

        case .windowDestroyed(let element, let pid):
            let window = AXWindow(element: element, pid: pid)
            unmanageOnceClosed(window, wasOnScreen: isExpectedOnScreen(window))

        case .focusChanged(let pid):
            focusChanged(pid: pid)

        case .appActivated(let pid):
            focusChanged(pid: pid, activated: true)

        case .titleChanged(let window):
            if let node = nodes[window], let title = backend.title(of: window) { retitle(node, title) }

        case .windowMovedOrResized(let window):
            if nodes[window] != nil, !isMouseDown() {
                movedWindows.insert(window)
                scheduleNativeFullscreenCheck()
            }
            guard let node = nodes[window], let ws = workspace(of: node), isVisible(ws) else { return }
            if hiddenWindows.contains(window) { return }
            if node.parent == nil {
                guard outputs.count > 1, isMouseDown() else { return }
                node.wasDragged = true
                scheduleSnapbackAfterDrag()
            } else {
                // Apps adjust their frames after we set them, so only snap a
                // window back after a mouse drag moves it.
                guard isMouseDown() else { return }
                // The moves of a window in motion are our steps, not a drag.
                if motions[window] == nil, temporarilyParked[window] == nil,
                   let assigned = assignedFrames[window],
                   // If the app is busy, assume that the user dragged it.
                   backend.frame(of: window).map({ assigned.differs(from: $0, tolerance: 2) })
                       ?? backend.isBusy(pid: window.pid) {
                    assignedFrames[window] = nil
                    node.displayID = nil
                    scheduleSnapbackAfterDrag()
                }
            }

        case .minimizeChanged(let window):
            guard let node = nodes[window], let minimized = backend.isMinimized(window) else { return }
            minimizeChanged(node, to: minimized)
        }
    }

    private func retitle(_ node: WindowNode, _ title: String) {
        guard title != node.lastKnownTitle else { return }
        node.lastKnownTitle = title
        if let ws = workspace(of: node), isVisible(ws) { refreshBars() }
    }

    private func minimizeChanged(_ node: WindowNode, to minimized: Bool) {
        node.minimized = minimized
        if let ws = workspace(of: node), isVisible(ws) {
            if minimized, ws === current, current.focusedWindow === node,
               let next = current.allWindows.first(where: { !$0.minimized && $0 !== node }) {
                focus(node: next)
            } else {
                scheduleRelayout()
            }
        } else if heldHides[node.window.pid] != nil {
            // An app in `heldHides` isn't hidden yet, so a window taken out
            // of the Dock is on screen.
            parkUntilHidden([node.window])
        }
    }

    // MARK: - macOS fullscreen
    //
    // The window is on a Space of its own on one display. The layout skips it.

    private func display(of fullscreen: NativeFullscreen) -> UInt32? {
        guard case .on(let frame) = fullscreen else { return nil }
        return (output(at: frame) ?? focusedOutput).id
    }

    private func nativeFullscreenChanged(_ node: WindowNode, to display: UInt32?) {
        let window = node.window
        debugLog("macOS fullscreen: \(describe(node)) \(display.map { "on display \($0)" } ?? "left it")")
        node.fullscreenExitSweeps = display == nil ? 2 : 0
        node.nativeFullscreenDisplay = display
        node.displayID = nil
        node.sizeChecks = nil
        cancelMotion(window)
        assignedFrames[window] = nil
        if let frame = temporarilyParked.removeValue(forKey: window), node.parent == nil { node.stashedFrame = frame }
        if display == nil {
            if isShown(window) {
                correctFrames(afterFullscreen: [node])
            } else if !hiddenApps.contains(window.pid), heldHides[window.pid] == nil {
                park(window)
            }
        }
        scheduleRelayout()
    }

    /// The bars and raises of a display depend on the Space it shows.
    func activeSpaceChanged() { scheduleRelayout() }

    /// Windows that moved or resized since shoji last checked whether they're in
    /// macOS fullscreen, which has no notification.
    private var movedWindows: Set<AXWindow> = []
    private var isCheckingNativeFullscreen = false

    private func scheduleNativeFullscreenCheck() {
        guard !movedWindows.isEmpty, !isCheckingNativeFullscreen else { return }
        isCheckingNativeFullscreen = true
        scheduleAfter(0.1) { [weak self] in
            guard let self else { return }
            let windows = self.movedWindows.filter { self.nodes[$0] != nil }
            self.movedWindows.removeAll()
            let before = self.nodes.mapValues(ReadState.init)
            self.backend.survey(pids: [], windows: Array(windows)) { [weak self] survey in
                guard let self else { return }
                self.isCheckingNativeFullscreen = false
                // `reconcileAfterWake` sweeps.
                if !self.isSettling {
                    self.update(from: survey, before: before)
                    self.correctFrames(afterFullscreen: windows.compactMap { self.nodes[$0] })
                }
                self.scheduleNativeFullscreenCheck()
            }
        }
    }

    private func correctFrames(afterFullscreen candidates: [WindowNode]) {
        for node in candidates where node.fullscreenExitSweeps > 0 {
            guard let ws = workspace(of: node), isVisible(ws) else { continue }
            if node.parent != nil {
                node.sizeChecks = 0
            } else {
                moveFloating(node, to: output(of: ws))
            }
        }
        scheduleSizeCheck()
    }

    /// i3: a window that goes fullscreen on another display joins the workspace there.
    /// So does one that stays on screen after its workspace left, because its app
    /// can't be hidden.
    private func joinNativeFullscreenDisplays() {
        for node in nodes.values {
            guard let display = node.nativeFullscreenDisplay, let old = workspace(of: node),
                  let output = outputs.first(where: { $0.id == display }), output.visible !== old,
                  isVisible(old) || isStuckOnScreen(node) else { continue }
            let hadFocus = old === current && old.focusedWindow === node
            let destination = output.visible
            debugLog("macOS fullscreen: \(describe(node)) joins ws \(destination.name) on \(output.name)")
            transfer(node, from: old, to: destination)
            if old.isEmpty, !isVisible(old) { workspaces.removeAll { $0 === old } }
            if hadFocus { focusedOutput = output }
            if hadFocus || destination !== current {
                destination.recordFocus(node)
            } else if destination.focusedWindow === node {
                // The workspace was empty, so Finder has the focus.
                requestFocus(node.window)
            }
        }
    }

    private func isStuckOnScreen(_ node: WindowNode) -> Bool {
        let pid = node.window.pid
        let isHiding = hiddenApps.contains(pid) || pendingHides.contains(pid) || heldHides[pid] != nil
        return node.nativeFullscreenDisplay != nil && (!isHiding || hasVisibleWindows(pid)) && fillsScreen(node)
    }

    /// Whether the window is in macOS fullscreen and its Space is on screen. The user
    /// can swipe to another one.
    private func fillsScreen(_ node: WindowNode) -> Bool {
        guard node.nativeFullscreenDisplay != nil else { return false }
        return node.windowID.map { backend.isOSWindowOnScreen(id: $0) == true } ?? true
    }

    private func isCovered(_ output: Output) -> Bool {
        nodes.values.contains { $0.nativeFullscreenDisplay == output.id && fillsScreen($0) }
    }

    var now: () -> Date = { Date() }
    var isMouseDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }

    // MARK: - Focus-event provenance
    //
    // shoji records, by pid, each change it makes that will cause a focus event,
    // and matches events to the records, not to a time window. The sweep clears
    // records whose event didn't come.

    /// Apps with a `requestHide` that hasn't taken effect. Until it does,
    /// `focusChanged` drops the app's focus events unless the app is in front.
    private var pendingHides: Set<pid_t> = []

    /// Apps that may focus another of their windows after shoji parked some of
    /// them or their focused window closed. `focusChanged` drops the app's
    /// next focus event that arrives while it isn't in front.
    private var expectedFallout: Set<pid_t> = []

    /// The focus shoji last requested, until a focus event from the app
    /// answers it, or the next sweep. `activate()` isn't immediate; until it
    /// takes effect, `frontmostApplication` returns the old app. `window` is
    /// nil for `requestFallbackFocus`.
    private struct FocusRequest {
        let pid: pid_t
        let window: AXWindow?
        var reasserted = false
    }
    private var focusRequest: FocusRequest?
    /// Apps that shoji activated, until macOS reports it or the next sweep.
    private var requestedActivations: Set<pid_t> = []

    private func requestFocus(_ window: AXWindow) {
        // macOS doesn't report the active app as activated.
        if backend.frontmostPid() != window.pid { requestedActivations.insert(window.pid) }
        // macOS doesn't send an event if the window already has focus.
        if hasFocus(window) {
            focusRequest = nil
        } else {
            focusRequest = FocusRequest(pid: window.pid, window: window)
            Profiler.asyncBegin("focus → answered", pid: window.pid)
        }
        backend.focus(window)
        // After `backend.focus`, so Finder is only hidden once focus is requested elsewhere.
        endStandIn()
        // macOS doesn't report an app active again if it still is, so this is the
        // only chance to drop its hide.
        if heldHides[window.pid] != nil { releaseHeldHides() }
    }

    /// False if a request for another window is pending, since that window can
    /// still take the focus.
    private func hasFocus(_ window: AXWindow) -> Bool {
        if let pending = focusRequest, pending.window != window { return false }
        return backend.frontmostPid() == window.pid && backend.focusedWindow(pid: window.pid) == window
    }

    /// Focuses Finder if the workspace is empty.
    private func requestFocusOnCurrentWorkspace() {
        if let node = current.focusedWindow { requestFocus(node.window) } else { requestFallbackFocus() }
    }

    /// Finder, when it's frontmost for an empty workspace and shoji manages its
    /// windows. Its windows are parked, not hidden. Only hide it after
    /// requesting focus elsewhere, or macOS picks the next frontmost app.
    private var standIn: pid_t?

    private func requestFallbackFocus() {
        guard let pid = backend.fallbackPid() else { return }
        if standIn != pid, managesWindows(of: pid) {
            debugLog("fallback: pid \(pid) is managed; parking its windows to stand in")
            // Activating Finder unhides it, so park its windows first.
            parkOffWorkspaceWindows(of: pid)
            hiddenApps.remove(pid)
            heldHides[pid] = nil
            standIn = pid
        }
        // A pending focus request for a window would still bring its app in front of Finder.
        if backend.frontmostPid() == pid, focusRequest?.window == nil, !backend.isAppHidden(pid: pid) {
            focusRequest = nil
            return
        }
        backend.activateFallback()
        focusRequest = FocusRequest(pid: pid, window: nil)
    }

    private func endStandIn() {
        guard let pid = standIn else { return }
        standIn = nil
        retireIfOffScreen(pid: pid)
        // Activating it brought its window on another display to the front.
        if hasVisibleWindows(pid) { raiseAgain() }
    }

    private func reassert(_ request: FocusRequest) {
        if let window = request.window { requestFocus(window) } else { requestFallbackFocus() }
    }

    /// Any focus event from Finder completes the fallback request.
    private func reapFallbackRequest(confirmedBy pid: pid_t) -> Bool {
        guard let pending = focusRequest, pending.window == nil, pending.pid == pid else { return false }
        focusRequest = nil
        return true
    }

    /// A cmd-tab that macOS hasn't completed. The first app other than `from`
    /// to come to the front with a managed window completes it (Steam passes
    /// activation to a helper process that owns its windows). Escape, a shoji
    /// command or the second sweep after cmd is released clears it, since
    /// selecting the app that's in front doesn't send an event.
    private struct AppSwitch {
        let from: pid_t?
        var committed = false
        var seenBySweep = false
    }
    private var appSwitch: AppSwitch?
    var hasPendingAppSwitchForTests: Bool { appSwitch != nil }

    func appSwitcher(_ phase: AppSwitcherPhase) {
        switch phase {
        case .opened:
            appSwitch = AppSwitch(from: backend.frontmostPid())
        case .committed:
            appSwitch?.committed = true
        case .cancelled:
            appSwitch = nil
        }
        debugLog("app switcher: \(phase)\(appSwitch?.from.map { " (it opened over pid \($0))" } ?? "")")
    }

    private func answersAppSwitch(_ pid: pid_t, inFront: Bool) -> Bool {
        guard let pending = appSwitch, pending.from != pid, inFront else { return false }
        appSwitch = nil
        return true
    }

    /// Apps that shoji hides when another app is frontmost and on screen
    /// (`hideWouldPromote`). The value is true after a sweep found the app
    /// still here.
    private var heldHides: [pid_t: Bool] = [:]
    private var heldHideCheckScheduled = false
    var heldHidePidsForTests: Set<pid_t> { Set(heldHides.keys) }
    /// The app that macOS last reported active. `frontmostApplication` can
    /// return the previous app for a short time after.
    private var reportedActive: pid_t?

    /// Whether hiding this app can make macOS pick the next frontmost app. That
    /// happens when the app is frontmost, and also when any app hides before
    /// the frontmost one is on screen.
    private func hideWouldPromote(_ pid: pid_t) -> Bool {
        if focusRequest?.pid == pid || focusedAppIsOffScreen { return true }
        return backend.frontmostPid() == pid && (reportedActive ?? pid) == pid
    }

    /// True if macOS doesn't show the windows of an app that shoji hid, and the
    /// app is frontmost or about to be. macOS can report an app active before it
    /// shows them.
    private var focusedAppIsOffScreen: Bool {
        guard let front = reportedActive ?? backend.frontmostPid() else { return false }
        // `retire` hides a frontmost app that also has windows here at once, so
        // hide the others before it, or macOS activates one of them.
        guard let pid = hasVisibleWindows(front) ? front : current.focusedWindow?.window.pid,
              hiddenApps.contains(pid) || appearing.contains(pid) || lateToShow.contains(pid) else { return false }
        // Its other windows can be on another macOS Space.
        let shown = visibleWindows.filter { $0.window.pid == pid && !$0.minimized }
            .compactMap(\.windowID).map { backend.isOSWindowOnScreen(id: $0) }
        return !shown.isEmpty && shown.allSatisfy { $0 == false }
    }

    private func releaseHeldHides() {
        for pid in Array(heldHides.keys) {
            if !managesWindows(of: pid) {
                heldHides[pid] = nil
            } else if hasVisibleWindows(pid) {
                heldHides[pid] = nil
                parkOffWorkspaceWindows(of: pid)
            } else if !hideWouldPromote(pid) {
                heldHides[pid] = nil
                debugLog("held hide: another app than pid \(pid) is frontmost and on screen; hiding it")
                requestHide(pid: pid)
            }
        }
    }

    private func settleHeldHides() {
        releaseHeldHides()
        // `raiseOnceShown` or the sweep releases them once the app shows.
        guard !heldHides.isEmpty, focusRequest == nil, !focusedAppIsOffScreen else { return }
        debugLog("held hide: pids \(heldHides.keys.sorted()) are still frontmost; asking for focus")
        requestFocusOnCurrentWorkspace()
    }

    private func scheduleHeldHideCheck() {
        guard !heldHideCheckScheduled else { return }
        heldHideCheckScheduled = true
        enqueue { [weak self] in
            self?.heldHideCheckScheduled = false
            self?.settleHeldHides()
        }
    }

    /// Windows at `parkCorner` that shoji will move back, with the frame to
    /// restore:
    /// - A window of a workspace that left the screen, until its app's hide
    ///   takes effect. A cmd-tab shows a hidden app's windows before shoji can
    ///   move them.
    /// - A window behind others (`windowsBehind`) whose app was just unhidden,
    ///   until those in front are raised (`raiseOnceShown`).
    private var temporarilyParked: [AXWindow: CGRect] = [:]
    var temporarilyParkedForTests: Set<AXWindow> { Set(temporarilyParked.keys) }

    /// Move the windows to the corner, in the given order.
    private func parkUntilHidden(_ windows: [AXWindow]) {
        for window in windows {
            // The windows of a busy app stay on screen until the hide.
            guard let node = nodes[window], temporarilyParked[window] == nil, node.isPlaced,
                  !isShown(window), !hiddenApps.contains(window.pid),
                  let frame = backend.frame(of: window) else { continue }
            temporarilyParked[window] = frame
            backend.setPosition(window, parkCorner)
        }
    }

    private func backToFront(_ workspace: Workspace) -> [AXWindow] {
        let focused = workspace.focusedWindow?.window
        func rank(_ window: AXWindow) -> Int {
            window == focused ? 2 : lastRaised.contains(window) ? 1 : 0
        }
        return workspace.allWindows.map(\.window).sorted { rank($0) < rank($1) }
    }

    private func restoreParkedWindows(where selected: (AXWindow) -> Bool) {
        for (window, frame) in temporarilyParked where selected(window) {
            temporarilyParked[window] = nil
            backend.setPosition(window, frame.origin)
        }
        scheduleSizeCheck()
    }

    /// True from a workspace switch until macOS reports the focused window's app
    /// active. macOS shows an unhidden app's windows behind those of the active
    /// app but in front of all others, so until then `applyLayout` leaves the
    /// apps in `behindArrival` hidden.
    private var awaitingArrival = false
    private var arrivalCount = 0
    var awaitingArrivalForTests: Bool { awaitingArrival }

    /// Call it after the switch's hides and before its layout.
    private func beginArrival() {
        awaitingArrival = false
        guard let pid = current.focusedWindow?.window.pid else { return }
        // Its own hide, or a focus request for another app, can still make
        // `reportedActive` wrong.
        let requestedElsewhere = focusRequest.map { $0.pid != pid } ?? false
        guard reportedActive != pid || pendingHides.contains(pid) || requestedElsewhere else { return }
        awaitingArrival = true
        arrivalCount += 1
        let arrival = arrivalCount
        // macOS can ignore the focus request, and then never reports the app.
        scheduleAfter(0.3) { [weak self] in
            guard let self, self.awaitingArrival, self.arrivalCount == arrival else { return }
            debugLog("arrival: the focused app wasn't reported active; unhiding the apps behind it anyway")
            self.endArrival()
        }
    }

    private func endArrival() {
        awaitingArrival = false
        if !hiddenApps.isDisjoint(with: windowsOnScreen.map(\.pid)) { scheduleRelayout() }
    }

    /// The other apps with a tiled window that overlaps the focused one, such
    /// as an inactive tab. An app hides as a whole, so if it also has a window
    /// in plain view, that window shows late.
    private func behindArrival(_ frames: [(AXWindow, CGRect)]) -> Set<pid_t> {
        guard awaitingArrival, let focused = current.focusedWindow?.window,
              let front = frames.first(where: { $0.0 == focused })?.1.insetBy(dx: 1, dy: 1) else { return [] }
        return Set(frames.filter { $0.0.pid != focused.pid && $0.1.intersects(front) }.map(\.0.pid))
    }

    /// Unhidden apps whose windows may not be on screen yet.
    private var appearing: Set<pid_t> = []
    private var appearanceCount = 0
    /// Apps whose windows weren't on screen when `raiseOnceShown` stopped. The
    /// sweep raises again when they are, and releases `heldHides`.
    private var lateToShow: Set<pid_t> = []

    /// macOS shows the app's windows later, in front of every app but the
    /// active one. A raise before that doesn't keep the others in front.
    private func unhide(pid: pid_t) {
        // Before the unhide, so the move is unseen.
        if hiddenApps.remove(pid) != nil { parkWindowsOffScreen(of: pid) }
        backend.unhideApp(pid: pid)
        appearing.insert(pid)
        raiseOnceShown()
    }

    private func raiseOnceShown(attempt: Int = 0) {
        appearanceCount += 1
        let appearance = appearanceCount
        scheduleAfter(0.01) { [weak self] in
            guard let self, self.appearanceCount == appearance else { return }
            // A window on another macOS Space never shows, so stop after 0.3 s.
            let missing = self.appearing.filter { !self.hasShown($0) }
            self.releaseHeldHides()
            // A busy app only shows its windows once it answers.
            if attempt < 30, missing.contains(where: { !self.backend.isBusy(pid: $0) }) {
                self.raiseOnceShown(attempt: attempt + 1)
                return
            }
            self.lateToShow.formUnion(missing)
            self.appearing.removeAll()
            self.raise(self.computeLayout())
            self.restoreParkedWindows(where: self.isShown)
        }
    }

    /// Whether each of the app's windows on a visible workspace is on screen.
    private func hasShown(_ pid: pid_t) -> Bool {
        !visibleWindows.contains { node in
            guard node.window.pid == pid, !node.minimized, let id = node.windowID else { return false }
            return backend.isOSWindowOnScreen(id: id) == false
        }
    }

    /// The tiled windows that overlap one that `raise` puts in front of them,
    /// such as those in inactive tabs. It leaves out a window that only the
    /// focused one covers, since macOS keeps the active app in front.
    private func windowsBehind(_ layout: LayoutResult) -> [AXWindow: CGRect] {
        let focused = current.focusedWindow?.window
        var rank: [AXWindow: Int] = [:]
        for (i, window) in layout.raised.enumerated() { rank[window] = i }
        let raised = layout.frames.filter { rank[$0.0] != nil && $0.0 != focused }
        let behind = layout.frames.filter { window, rect in
            window != focused && raised.contains { front, frontRect in
                rank[front, default: -1] > rank[window, default: -1]
                    && frontRect.insetBy(dx: 1, dy: 1).intersects(rect)
            }
        }
        return Dictionary(behind) { first, _ in first }
    }

    /// Apps that don't hide, which shoji took focus back from since the last
    /// sweep. Some send activation events nonstop, and each refocus flickers.
    private var refocusedAwayFrom: Set<pid_t> = []

    /// A focus event whose focused window couldn't be read. An app can send
    /// bursts of focus events, so each app has one at a time.
    private struct FocusRetry {
        let attempt: Int
        var activated: Bool
    }
    private var focusRetries: [pid_t: FocusRetry] = [:]
    var hasPendingFocusRetryForTests: Bool { !focusRetries.isEmpty }

    private func retryFocus(_ pid: pid_t) {
        guard let retry = focusRetries[pid] else { return }
        focusChanged(pid: pid, attempt: retry.attempt, activated: retry.activated)
    }

    /// `activated` is true for NSWorkspace's activation notification, and
    /// false for an AX event, where the app changed its own focused window.
    private func focusChanged(pid: pid_t, attempt: Int = 0, activated: Bool = false) {
        let isOurs = activated && attempt == 0 && requestedActivations.remove(pid) != nil
        if activated, attempt == 0 {
            reportedActive = pid
            releaseHeldHides()
            if awaitingArrival, current.focusedWindow?.window.pid == pid { endArrival() }
        }
        // shoji requested this Finder activation, so it isn't the user's.
        if reapFallbackRequest(confirmedBy: pid) {
            debugLog("focusChanged pid \(pid): answers our fallback request")
            if attempt > 0 { focusRetries[pid] = nil }
            return
        }
        if attempt == 0, focusRetries[pid] != nil {
            debugLog("focusChanged pid \(pid): coalesced into the in-flight retry chain")
            if activated { focusRetries[pid]?.activated = true }
            return
        }
        var continuing = false
        defer { if !continuing { focusRetries[pid] = nil } }

        guard !renamePrompt.isOpen, !titleBars.isRenaming else {
            debugLog("focusChanged pid \(pid): dropped; rename in progress")
            return
        }
        if isSettling {
            debugLog("focusChanged pid \(pid): dropped; settling after wake/unlock")
            return
        }
        // After a cmd-tab, macOS reports the selected app active while
        // `frontmostApplication` returns the previous app, so during a switch
        // an activation of an app other than `from` counts as in front.
        let canBeSelectedApp = activated && appSwitch.map { $0.from != pid } ?? false
        func inFront() -> Bool { canBeSelectedApp || backend.frontmostPid() == pid }
        // macOS doesn't activate a hidden or hiding app by itself, so such an
        // app in front is the user's doing. An app that doesn't hide activates
        // itself, so for it, being in front proves nothing.
        let vouchable = !isHideResistant(pid)
        var onlyTheUserCouldHaveDoneThis = false
        // shoji left this app frontmost, so a focused-window change isn't the
        // user's, but an activation is; shoji doesn't activate an app it will hide.
        if heldHides[pid] != nil {
            guard activated, !isOurs else {
                debugLog("focusChanged pid \(pid): dropped; shoji holds the hide of this app")
                return
            }
            debugLog("focusChanged pid \(pid): active again while shoji held its hide; the user's")
            onlyTheUserCouldHaveDoneThis = vouchable
        }
        // Hiding, parking and closing never bring the app itself to the front.
        if pendingHides.contains(pid) {
            if backend.isAppHidden(pid: pid) {
                hideTookEffect(pid)
            } else if inFront() {
                debugLog("focusChanged pid \(pid): frontmost; user activation outranks our in-flight hide")
                onlyTheUserCouldHaveDoneThis = vouchable
            } else {
                debugLog("focusChanged pid \(pid): dropped; our hide is in flight")
                return
            }
        }
        // On a cmd-tab to a hidden app, the activation arrives before the app
        // reads as unhidden, so a hidden app in front is the user's switch.
        if backend.isAppHidden(pid: pid) {
            if inFront() {
                debugLog("focusChanged pid \(pid): reads hidden but is frontmost; honoring cmd-tab, unhide in flight")
                onlyTheUserCouldHaveDoneThis = vouchable
            } else {
                debugLog("focusChanged pid \(pid): dropped; app is hidden")
                return
            }
        } else if hiddenApps.contains(pid), inFront() {
            // The user unhid it.
            debugLog("focusChanged pid \(pid): we hid it, yet it is frontmost; the user's, not a promotion")
            onlyTheUserCouldHaveDoneThis = vouchable
        }
        // Apps often don't send an event after a park or close, and the entry
        // would then drop the user's cmd-tab.
        if !inFront(), expectedFallout.remove(pid) != nil {
            debugLog("focusChanged pid \(pid): dropped; expected fallout from our own park/close")
            return
        }
        // An app that is still launching doesn't answer, and the read below
        // would block the main thread until it does.
        if activated, attempt == 0, observers[pid] == nil,
           registering.contains(pid) || managedAppPids().contains(pid) {
            debugLog("focusChanged pid \(pid): waiting for the app to answer")
            observe(pid: pid)
            return
        }
        guard let window = backend.focusedWindow(pid: pid) else {
            if backend.isBusy(pid: pid) {
                debugLog("focusChanged pid \(pid): the app is busy; `appAnswered` tries again")
                continuing = true
                focusRetries[pid] = FocusRetry(attempt: max(attempt, 1), activated: activated)
            } else if attempt < 3 {
                debugLog("focusChanged pid \(pid): focused-window read failed, retry \(attempt + 1)/3")
                continuing = true
                focusRetries[pid] = FocusRetry(attempt: attempt + 1, activated: activated)
                scheduleAfter(0.3) { [weak self] in self?.retryFocus(pid) }
            } else {
                debugLog("focusChanged pid \(pid): DROPPED after 3 retries; focus state may now be stale")
            }
            return
        }
        // A window the app focused instead of the one we requested isn't the
        // user's choice, so keep our focus record.
        if let pending = focusRequest, pending.pid == pid, let asked = pending.window {
            guard asked == window else {
                repeatFocusRequestOnce(pending, after: "app focused a window we did not ask for", from: pid)
                return
            }
            focusRequest = nil
            Profiler.asyncEnd("focus → answered", pid: pid)
        }
        guard let node = nodes[window] else {
            // Some apps never send AXWindowCreated.
            debugLog("focusChanged pid \(pid): unknown window, adopting with focus")
            if manage(window: window, focusIt: true) != nil, answersAppSwitch(pid, inFront: inFront()) {
                debugLog("focusChanged pid \(pid): that answers the user's app switch")
            }
            return
        }
        guard let workspace = workspace(of: node) else {
            debugLog("focusChanged pid \(pid): dropped; \(describe(node)) belongs to no workspace")
            return
        }
        // A cmd-tab overrides each rule below that infers the cause.
        let userSwitched = answersAppSwitch(pid, inFront: inFront())
        if userSwitched {
            debugLog("focusChanged pid \(pid): answers the user's app switch")
            onlyTheUserCouldHaveDoneThis = true
        } else if attempt > 0, let pending = focusRequest, pending.pid != pid {
            // shoji has requested another focus since the event.
            onlyTheUserCouldHaveDoneThis = false
        }
        if !isVisible(workspace) {
            focusArrived(on: node, offScreen: workspace, userSwitched: userSwitched,
                         byUser: onlyTheUserCouldHaveDoneThis, inFront: inFront())
            return
        }
        // Each `backend.focus` causes an event for the window it focused.
        guard workspace.focusedWindow !== node || workspace !== current else { return }
        // An app that isn't in front changed its own focused window (a raise
        // does this); the user didn't.
        guard inFront() else {
            debugLog("focusChanged pid \(pid): dropped; \(describe(node)) is not in the frontmost app")
            return
        }
        // Another app came to the front while our focus request was pending.
        if !onlyTheUserCouldHaveDoneThis, let pending = focusRequest, pending.pid != pid {
            repeatFocusRequestOnce(pending, after: "another app took the focus we asked for", from: pid)
            return
        }
        debugLog("focusChanged pid \(pid): recording focus on \(describe(node))")
        // The user chose this window over our request. A pending request keeps
        // its app from hiding (`hideWouldPromote`).
        if let pending = focusRequest, pending.pid != pid { focusRequest = nil }
        if workspace !== current { focusedOutput = output(of: workspace) }
        workspace.recordFocus(node)
        scheduleRelayout()
    }

    /// Switches to the window's workspace, which isn't on screen, if the user
    /// caused the focus event. `byUser` is true if only the user could have,
    /// and `userSwitched` if the event completes a cmd-tab.
    private func focusArrived(on node: WindowNode, offScreen workspace: Workspace, userSwitched: Bool,
                              byUser: Bool, inFront: Bool) {
        let pid = node.window.pid
        // While our focus request for another app is pending, this event
        // isn't the user's. Request again, and unhide the requested app
        // if a late hide hid it.
        if !byUser, let pending = focusRequest, pending.pid != pid {
            debugLog("focusChanged pid \(pid): dropped; our focus request for"
                     + " pid \(pending.pid) is still outstanding; re-asserting")
            if pending.window != nil, backend.isAppHidden(pid: pending.pid) {
                unhide(pid: pending.pid)
            }
            reassert(pending)
            scheduleRelayout()
            return
        }
        // With no request pending, an app in front was brought there by the user.
        guard inFront else {
            debugLog("focusChanged pid \(pid): dropped; on ws \(workspace.name) but no longer frontmost")
            return
        }
        // A late hide can hide the app the user is on, and macOS then
        // activates another app. Unhide and refocus instead of following.
        if !userSwitched, current.focusedWindow == nil, let finder = standIn, finder != pid,
           backend.isAppHidden(pid: finder) {
            debugLog("focusChanged pid \(pid): promotion after a stale hide buried the stand-in"
                     + "; unhiding it and asking for its focus instead of following")
            backend.unhideApp(pid: finder)
            requestFallbackFocus()
            return
        }
        if !userSwitched, let here = current.focusedWindow, here.window.pid != pid,
           !hiddenApps.contains(here.window.pid), backend.isAppHidden(pid: here.window.pid) {
            debugLog("focusChanged pid \(pid): promotion after a stale hide buried"
                     + " \(describe(here)); unhiding and re-focusing instead of following")
            unhide(pid: here.window.pid)
            focus(node: here)
            return
        }
        if !userSwitched, pid == standIn {
            debugLog("focusChanged pid \(pid): not following; it stands in for this empty workspace")
            return
        }
        // macOS often activates apps that don't hide, so only follow one
        // after a cmd-tab (a Dock click on one doesn't switch workspace).
        // Take focus back, or keys go to a parked window.
        if !userSwitched, isHideResistant(pid) {
            debugLog("focusChanged pid \(pid): not following; this app refuses to hide,"
                     + " so macOS can promote it at any time")
            if refocusedAwayFrom.insert(pid).inserted, let here = current.focusedWindow {
                focus(node: here)
            }
            return
        }
        // i3: follow focus to another workspace.
        log("following focus to workspace \(workspace.name) (pid \(pid))")
        switchTo(workspace: workspace, focusing: node)
    }

    /// Drops the request if it's for Finder or was already repeated.
    private func repeatFocusRequestOnce(_ request: FocusRequest, after event: String, from pid: pid_t) {
        guard !request.reasserted, let window = request.window else {
            debugLog("focusChanged pid \(pid): \(event) again; dropping the request, keeping the focus record")
            focusRequest = nil
            raiseAgain()
            return
        }
        debugLog("focusChanged pid \(pid): \(event); sending the request again, keeping the focus record")
        focusRequest?.reasserted = true
        backend.focus(window)
        raiseAgain()
    }

    private func appLaunched(_ app: NSRunningApplication) {
        guard shouldManage(app: app) else { return }
        observe(pid: app.processIdentifier)
    }

    /// An app launched from a bare executable only becomes a regular app when
    /// it creates its window, after the launch notification.
    func adoptLateApps() {
        for pid in managedAppPids() where observers[pid] == nil {
            if !seenApps.contains(pid) {
                log("adopting \(backend.appName(pid: pid) ?? "pid \(pid)"), which became a regular app after launch")
                repaired("late app adopted")
            }
            observe(pid: pid)
        }
    }

    func appTerminated(_ pid: pid_t) {
        observers[pid] = nil
        registering.remove(pid)
        seenApps.remove(pid)
        hiddenApps.remove(pid)
        // pids are reused, so drop this pid from these records.
        pendingHides.remove(pid)
        lastUnhidden[pid] = nil
        heldHides[pid] = nil
        expectedFallout.remove(pid)
        requestedActivations.remove(pid)
        refusedHide.remove(pid)
        hideResistant.remove(pid)
        focusRetries[pid] = nil
        if standIn == pid { standIn = nil }
        for window in windows(of: pid) { unmanage(window: window) }
    }

    private func hideTookEffect(_ pid: pid_t) {
        pendingHides.remove(pid)
        restoreParkedWindows { $0.pid == pid }
        guard hideResistant.remove(pid) != nil else { return }
        if let name = backend.appName(pid: pid), resistantNames.remove(name) != nil {
            saveResistantNames(resistantNames)
        }
    }

    private func isHideResistant(_ pid: pid_t) -> Bool {
        if hideResistant.contains(pid) { return true }
        guard let name = backend.appName(pid: pid),
              resistantNames.contains(name) else { return false }
        hideResistant.insert(pid)
        return true
    }

    private func reapPendingHides() {
        for pid in pendingHides where backend.isAppHidden(pid: pid) {
            hideTookEffect(pid)
            repaired("hide confirmed")
        }
        for pid in Array(hideResistant) where backend.isAppHidden(pid: pid) {
            hideTookEffect(pid)
            repaired("refusing app found hidden")
        }
    }

    // MARK: - Sleep / wake
    //
    // After wake or unlock, macOS unhides some apps and sends focus events for
    // many. shoji ignores focus events until `settlingUntil`, then reconciles
    // once.

    private let wakeSettleDuration: TimeInterval = 2.0
    var wakeSettleDurationForTests: TimeInterval { wakeSettleDuration }
    private var settlingUntil = Date.distantPast
    private var isSettling: Bool { now() < settlingUntil }
    private var wakeReconcileScheduled = false

    func systemDidWake(_ reason: String) {
        log("\(reason): ignoring focus events for \(wakeSettleDuration)s, then reconciling")
        settlingUntil = now().addingTimeInterval(wakeSettleDuration)
        // The z-order can change during sleep, so the next layout raises again.
        lastRaised.removeAll()
        // macOS can disable the event tap while the screen is locked.
        hotkeys.reenableIfNeeded()
        guard !wakeReconcileScheduled else { return }
        wakeReconcileScheduled = true
        armReconcileAlarm()
    }

    /// Wake and unlock arrive a second or two apart and each extends
    /// `settlingUntil`, so the alarm re-arms until that time has passed.
    private func armReconcileAlarm() {
        let remaining = max(0, settlingUntil.timeIntervalSince(now())) + 0.1
        scheduleAfter(remaining) { [weak self] in
            guard let self else { return }
            if self.now() < self.settlingUntil {
                self.armReconcileAlarm()
            } else {
                self.wakeReconcileScheduled = false
                self.reconcileAfterWake()
            }
        }
    }

    /// Make the screen match the tree.
    func reconcileAfterWake() {
        settlingUntil = .distantPast
        focusRetries.removeAll()
        pendingHides.removeAll()
        expectedFallout.removeAll()
        appSwitch = nil
        refusedHide.removeAll()
        // `hideResistant` is kept; sleep doesn't change which apps don't hide.
        lastRaised.removeAll()
        assignedFrames.removeAll()
        for node in nodes.values { node.displayID = nil }
        motions.removeAll()
        invalidStrikes.removeAll()
        refreshScreensIfChanged()

        let visiblePids = Set(visibleWindows.map { $0.window.pid })
        for pid in Set(nodes.keys.map(\.pid)) {
            if visiblePids.contains(pid) {
                if backend.isAppHidden(pid: pid) { unhide(pid: pid) }
                hiddenApps.remove(pid)
            } else if backend.isAppHidden(pid: pid) {
                hiddenApps.insert(pid)
                if standIn == pid { standIn = nil }
            } else {
                // `retire` does nothing for an app in `hiddenApps`.
                hiddenApps.remove(pid)
                retire(pid: pid)
            }
        }
        applyLayout()
        requestFocusOnCurrentWorkspace()
        sweep(afterWake: true)
        log("post-wake reconcile complete (workspace \(current.name))")
    }

    // MARK: - Sweep and hiding

    private struct SweepTally {
        var sweeps = 0
        var repairs: [String: Int] = [:]
    }
    private var periodicTally = SweepTally()
    private var wakeTally = SweepTally()
    private var sweepIsAfterWake = false
    private let startedAt = Date()
    var sweepRepairsForTests: [String: Int] { periodicTally.repairs }
    var wakeRepairsForTests: [String: Int] { wakeTally.repairs }

    /// Only call it from the sweep.
    private func repaired(_ kind: String, count: Int = 1) {
        guard count > 0 else { return }
        let total: Int
        if sweepIsAfterWake {
            wakeTally.repairs[kind, default: 0] += count
            total = wakeTally.repairs[kind]!
        } else {
            periodicTally.repairs[kind, default: 0] += count
            total = periodicTally.repairs[kind]!
        }
        debugLog("sweep: repaired; \(kind)\(sweepIsAfterWake ? " (after wake)" : ""), \(total) in total")
    }

    func logSweepStatistics() {
        let minutes = Int(Date().timeIntervalSince(startedAt) / 60)
        log("sweep statistics after \(minutes / 60) h \(minutes % 60) min:")
        for (title, tally) in [("periodic sweeps", periodicTally), ("sweeps after wake", wakeTally)] {
            log("  \(tally.sweeps) \(title), \(tally.repairs.values.reduce(0, +)) repairs")
            for (kind, count) in tally.repairs.sorted(by: { $0.key < $1.key }) {
                log("    \(kind): \(count)")
            }
        }
    }

    private var surveyCount = 0
    private var surveyInFlight: Int?

    func sweep(afterWake: Bool = false) {
        guard surveyInFlight == nil || afterWake else { return }
        surveyCount += 1
        let id = surveyCount
        surveyInFlight = id
        let before = nodes.mapValues(ReadState.init)
        backend.survey(pids: Array(observers.keys), windows: Array(nodes.keys)) { [weak self] survey in
            // A sweep after wake replaces the one that started before it.
            guard let self, self.surveyInFlight == id else { return }
            self.surveyInFlight = nil
            self.sweepIsAfterWake = afterWake
            Profiler.span("sweep") { self.sweepNow(survey, before: before) }
        }
    }

    private func sweepNow(_ survey: Survey, before: [AXWindow: ReadState]) {
        // While settling, busy apps list no windows and replaced elements read
        // as new windows. `reconcileAfterWake` sweeps afterwards.
        if isSettling {
            debugLog("sweep: skipped; settling after wake/unlock")
            return
        }
        if sweepIsAfterWake { wakeTally.sweeps += 1 } else { periodicTally.sweeps += 1 }
        if hotkeys.reenableIfNeeded() { repaired("event tap re-enabled") }
        if refreshScreensIfChanged() { repaired("displays re-read") }
        reapPendingHides()
        // Clear `expectedFallout` entries whose event didn't come, so they
        // can't drop a later event that the user causes.
        repaired("expected event did not come", count: expectedFallout.count)
        expectedFallout.removeAll()
        if !sweepIsAfterWake { requestedActivations.removeAll() }
        // The same for a focus request that no focus event answered, except the
        // one that `reconcileAfterWake` just made.
        let requestedFocus = focusRequest != nil
        if requestedFocus, !sweepIsAfterWake {
            repaired("focus request not answered")
            focusRequest = nil
        }
        // A sweep can run between the release of cmd and the activation.
        if let pending = appSwitch, pending.committed {
            if pending.seenBySweep {
                debugLog("sweep: retiring an app switch that got no answer")
                appSwitch = nil
                repaired("app switch not answered")
            } else {
                appSwitch?.seenBySweep = true
            }
        }
        refocusedAwayFrom.removeAll()
        sweepHeldHides()
        let known = Set(nodes.keys)
        for pid in observers.keys { _ = adopt(survey.windows[pid], of: pid) }
        let adopted = nodes.count - known.count
        repaired("window adopted", count: adopted)
        repaired("window element re-bound",
                 count: nodes.keys.filter { !known.contains($0) }.count - adopted)
        adoptLateApps()
        let unwatchedBefore = unwatched.count
        for window in unwatched { watch(window) }
        repaired("window events registered", count: unwatchedBefore - unwatched.count)
        correctFrames(afterFullscreen: Array(nodes.values))
        for node in nodes.values where node.fullscreenExitSweeps > 0 { node.fullscreenExitSweeps -= 1 }
        let corrected = update(from: survey, before: before)
        repaired("minimized state corrected", count: corrected.minimized)
        repaired("macOS fullscreen state corrected", count: corrected.fullscreen)
        for (window, node) in nodes {
            // shoji managed the window after the survey.
            guard let liveness = survey.liveness[window] else { continue }
            guard isGone(window, node, liveness) else { continue }
            unmanage(window: window)
            repaired("dead window removed")
        }
        for pid in hiddenApps where parkIfEscaped(pid) { repaired("escaped app parked") }
        // A hide can take effect after a later unhide, which hides an app whose
        // windows are on a visible workspace.
        for pid in Set(windowsOnScreen.map(\.pid))
        where !hiddenApps.contains(pid) && backend.isAppHidden(pid: pid) {
            debugLog("sweep: HEAL; pid \(pid) is hidden but has windows on the visible workspace; unhiding")
            unhide(pid: pid)
            scheduleRelayout()
            repaired("buried app unhidden")
        }
        let shownLate = lateToShow.filter(hasShown)
        if !shownLate.isEmpty {
            lateToShow.subtract(shownLate)
            raiseAgain()
            repaired("windows raised over a late one")
        }

        if !requestedFocus, followMissedFocus() { repaired("focus corrected") }

        saveSessionIfChanged()

        // The invariants only hold when no relayout is pending.
        if debugEnabled && !relayoutScheduled {
            for violation in invariantViolations() {
                log("INVARIANT VIOLATED: \(violation)")
            }
        }
    }

    /// Parks the off-workspace windows of an app that unhid itself. It skips
    /// `pendingHides`, which `verifyHidden` handles, and an app whose focused
    /// window is being read; the user may have switched to it.
    @discardableResult
    private func parkIfEscaped(_ pid: pid_t) -> Bool {
        guard hiddenApps.contains(pid), !pendingHides.contains(pid), focusRetries[pid] == nil,
              !backend.isAppHidden(pid: pid) else { return false }
        debugLog("pid \(pid) escaped hiding; parking its off-workspace windows")
        hiddenApps.remove(pid)
        parkOffWorkspaceWindows(of: pid)
        scheduleRelayout()
        return true
    }

    /// Records the focused window of the frontmost app if `focusChanged` missed
    /// it; macOS doesn't send the activation of a launching app again once its
    /// windows can be read. Returns false if nothing changed.
    @discardableResult
    private func followMissedFocus() -> Bool {
        // While a focus request is pending, the app in front is the previous one.
        guard focusRequest == nil, appSwitch == nil,
              let front = backend.frontmostPid(), hasVisibleWindows(front),
              let window = backend.focusedWindow(pid: front), let node = nodes[window],
              // On another workspace, macOS can have activated the app by itself.
              workspace(of: node) === current, current.focusedWindow !== node else { return false }
        focusChanged(pid: front)
        return current.focusedWindow === node
    }

    /// Call it once per window in a sweep, because it counts strikes.
    private func isGone(_ window: AXWindow, _ node: WindowNode, _ liveness: WindowLiveness) -> Bool {
        switch liveness {
        case .alive:
            invalidStrikes[window] = nil
            return false

        case .dead:
            // The window may have a new element. The window server reports a
            // closed native tab as alive, so read the app's list first.
            if let id = node.windowID {
                switch appStillExposes(windowID: id, pid: window.pid) {
                case true?:
                    invalidStrikes[window] = nil
                    debugLog("sweep: \(describe(node)) churned its element; awaiting rebind")
                    return false
                case nil:
                    debugLog("sweep: \(describe(node)) element dead but the app isn't answering; keeping")
                    return false
                case false?:
                    break
                }
                if !backend.isOSWindowAlive(id: id) {
                    debugLog("sweep: evicting \(describe(node)); its AX element is destroyed")
                    return true
                }
            }
            // After wake, an app can leave live windows out of its list.
            return isThirdStrike(window, node, "reads closed but its OS window is alive")

        case .unknown:
            // A timeout means the app is busy, not that the window is gone.
            guard let id = node.windowID else {
                return isThirdStrike(window, node, "has no window ID and doesn't answer")
            }
            guard !backend.isOSWindowAlive(id: id) else { return false }
            debugLog("sweep: evicting \(describe(node)); OS window \(id) is gone")
            return true
        }
    }

    private func isThirdStrike(_ window: AXWindow, _ node: WindowNode, _ reason: String) -> Bool {
        let strikes = (invalidStrikes[window] ?? 0) + 1
        invalidStrikes[window] = strikes
        debugLog("sweep: \(describe(node)) \(reason), strike \(strikes)/3")
        return strikes >= 3
    }

    /// The first sweep that finds an app still in `heldHides` requests focus
    /// again if it's frontmost. The second hides it, so keys don't go to
    /// parked windows.
    private func sweepHeldHides() {
        let held = heldHides.count
        releaseHeldHides()
        repaired("held hide released", count: held - heldHides.count)
        for (pid, seen) in heldHides where seen {
            debugLog("sweep: pid \(pid) is still in heldHides after a sweep; hiding it")
            heldHides[pid] = nil
            requestHide(pid: pid)
            repaired("held hide forced")
        }
        if !heldHides.isEmpty, focusRequest == nil, !focusedAppIsOffScreen {
            repaired("focus asked again for a held hide")
        }
        settleHeldHides()
        heldHides = heldHides.mapValues { _ in true }
        // An app that doesn't hide can be frontmost with all its windows parked.
        if heldHides.isEmpty, focusRequest == nil, appSwitch == nil,
           let front = backend.frontmostPid(), front != standIn,
           managesWindows(of: front), !hasVisibleWindows(front),
           isHideResistant(front), let here = current.focusedWindow {
            debugLog("sweep: pid \(front) refuses to hide and is frontmost with no window here"
                     + "; focusing \(describe(here))")
            requestFocus(here.window)
            repaired("focus taken back from a parked app")
        }
    }

    /// Hide the app, or hold the hide (`heldHides`) if macOS would then
    /// activate another app.
    /// `focusChanged` drops a hidden app's events but not those of an app whose
    /// windows are only parked, so only park `standIn` and apps that don't hide.
    private func retire(pid: pid_t) {
        guard !hiddenApps.contains(pid), managesWindows(of: pid) else { return }
        // It would look like the user's switch back to the app.
        focusRetries[pid] = nil
        if pid == standIn {
            parkOffWorkspaceWindows(of: pid)
            return
        }
        // Park at once, but still request the hide below; if it works,
        // `hideTookEffect` removes the app from `hideResistant`.
        if isHideResistant(pid) {
            debugLog("retire: pid \(pid) is hide-resistant; corner-parking up front")
            parkOffWorkspaceWindows(of: pid)
        }
        // The user came back to the app before shoji hid it.
        if heldHides[pid] != nil, windows(of: pid).allSatisfy(isShown) {
            heldHides[pid] = nil
            return
        }
        // Don't hide an app that `hideWouldPromote`, unless it has windows on
        // the new workspace, which `applyLayout` moves while the app is hidden.
        if !hasVisibleWindows(pid), hideWouldPromote(pid) {
            debugLog("retire: holding the hide of pid \(pid) until another app is frontmost and on screen")
            if heldHides[pid] == nil { heldHides[pid] = false }
            scheduleHeldHideCheck()
            return
        }
        heldHides[pid] = nil
        requestHide(pid: pid)
    }

    /// An app without a window on a visible workspace must be retired, or
    /// shoji follows its next focus event to another workspace.
    private func retireIfOffScreen(pid: pid_t) {
        if !hasVisibleWindows(pid) { retire(pid: pid) }
    }

    private func requestHide(pid: pid_t) {
        if backend.hideApp(pid: pid) {
            hiddenApps.insert(pid)
            pendingHides.insert(pid)
            verifyHidden(pid: pid)
        } else {
            debugLog("retire: no hideable app for pid \(pid); corner-parking its windows instead")
            parkOffWorkspaceWindows(of: pid)
        }
    }

    private func parkOffWorkspaceWindows(of pid: pid_t) {
        // With nothing parked, no focus event follows.
        guard parkWindowsOffScreen(of: pid) else { return }
        refusedHide.insert(pid)
        expectedFallout.insert(pid)
    }

    /// Returns false if every window of the app is on a visible workspace.
    @discardableResult
    private func parkWindowsOffScreen(of pid: pid_t) -> Bool {
        let onScreen = windowsOnScreen
        let offScreen = windows(of: pid).filter { !onScreen.contains($0) }
        for window in offScreen { park(window) }
        // Only a layout deals with these, since they can't be parked.
        if offScreen.contains(where: { nodes[$0]?.nativeFullscreenDisplay != nil }) { scheduleRelayout() }
        return !offScreen.isEmpty
    }

    /// A hide isn't immediate, and some apps don't hide at all, so check
    /// `isAppHidden` and park the windows of an app that stays visible.
    private func verifyHidden(pid: pid_t, attempt: Int = 0) {
        scheduleAfter(0.3) { [weak self] in
            guard let self else { return }
            guard self.hiddenApps.contains(pid) else {
                self.pendingHides.remove(pid)
                return
            }
            if self.backend.isAppHidden(pid: pid) {
                self.hideTookEffect(pid)
                return
            }
            if attempt < 2 {
                self.verifyHidden(pid: pid, attempt: attempt + 1)
                return
            }
            debugLog("verifyHidden: pid \(pid) refuses to hide; corner-parking its windows")
            self.hiddenApps.remove(pid)
            self.pendingHides.remove(pid)
            self.hideResistant.insert(pid)
            if let name = self.backend.appName(pid: pid),
               self.resistantNames.insert(name).inserted {
                self.saveResistantNames(self.resistantNames)
            }
            self.parkOffWorkspaceWindows(of: pid)
            self.scheduleRelayout()
        }
    }

    /// An earlier hide can take effect after the unhide, so unhide again if it
    /// does. All attempts run, because the app reading as visible doesn't mean
    /// the earlier hide has taken effect.
    private func verifyUnhidden(pid: pid_t, attempt: Int = 0) {
        scheduleAfter(0.3) { [weak self] in
            guard let self else { return }
            guard !self.hiddenApps.contains(pid),
                  self.hasVisibleWindows(pid)
            else { return }
            if self.backend.isAppHidden(pid: pid) {
                debugLog("verifyUnhidden: pid \(pid) lost the hide/unhide race; re-unhiding (attempt \(attempt + 1))")
                self.unhide(pid: pid)
                self.scheduleRelayout()
            }
            if attempt < 2 { self.verifyUnhidden(pid: pid, attempt: attempt + 1) }
        }
    }

    // MARK: - Layout

    private var snapbackScheduled = false
    /// In order, since a later raise puts a window in front.
    private var lastRaised: [AXWindow] = []

    private func scheduleSnapbackAfterDrag() {
        guard !snapbackScheduled else { return }
        snapbackScheduled = true
        scheduleAfter(0.25) { [weak self] in
            guard let self else { return }
            self.snapbackScheduled = false
            if self.isMouseDown() {
                self.scheduleSnapbackAfterDrag()
            } else {
                self.adoptDroppedFloats()
                self.applyLayout()
            }
        }
    }

    /// i3: a floating window dropped on another display joins the workspace there.
    private func adoptDroppedFloats() {
        for node in nodes.values where node.wasDragged {
            let frame = backend.frame(of: node.window)
            // `appAnswered` calls this again.
            if frame == nil, backend.isBusy(pid: node.window.pid) { continue }
            node.wasDragged = false
            guard node.parent == nil, let old = workspace(of: node), isVisible(old), old.fullscreen !== node,
                  let output = frame.flatMap(output(at:)), output.visible !== old else { continue }
            let hadFocus = old === current && old.focusedWindow === node
            transfer(node, from: old, to: output.visible)
            debugLog("drag: \(describe(node)) dropped on \(output.name)")
            if hadFocus { focus(node: node) }
        }
    }

    private func scheduleRelayout() {
        guard !relayoutScheduled else { return }
        relayoutScheduled = true
        Profiler.expectRelayout()
        enqueue { [weak self] in
            self?.relayoutScheduled = false
            Profiler.relayout { self?.applyLayout() }
        }
    }

    private func computeLayout() -> LayoutResult {
        var result = LayoutResult()
        for output in outputs {
            let focus = output === focusedOutput ? current.focusedWindow : nil
            let part = LayoutEngine(config: config, globalFocus: focus)
                .compute(workspace: output.visible, screen: output.frame)
            result.frames += part.frames
            // The bars would show over the fullscreen window, and a raise can make
            // macOS leave its Space.
            guard !isCovered(output) else { continue }
            result.raised += part.raised
            result.bars += part.bars
        }
        return result
    }

    private func applyLayout() {
        joinNativeFullscreenDisplays()
        refusedHide.subtract(visibleWindows.map { $0.window.pid })

        let result = Profiler.op("layout") { computeLayout() }
        let behind = windowsBehind(result)

        // Before the unhide below, so a window is in position when it shows.
        restoreParkedWindows { window in
            let waits = appearing.contains(window.pid) && behind[window]?.origin == temporarilyParked[window]?.origin
            return isShown(window) && !waits
        }

        // The layout only frames a floating window in fullscreen, so restore
        // floating ones to `stashedFrame`.
        for node in visibleWorkspaces.flatMap(\.floating) where node.nativeFullscreenDisplay == nil {
            if let stashed = node.stashedFrame {
                backend.setFrame(node.window, stashed)
                node.stashedFrame = nil
            }
            hiddenWindows.remove(node.window)
        }

        for ws in visibleWorkspaces {
            for node in ws.floating where node !== ws.fullscreen && node.nativeFullscreenDisplay == nil {
                guard let restore = node.preFullscreenFrame else { continue }
                backend.setFrame(node.window, restore)
                node.preFullscreenFrame = nil
                assignedFrames[node.window] = nil
            }
        }

        // The loop below wouldn't remove these from `hiddenWindows`.
        for node in visibleWindows where !node.isPlaced {
            hiddenWindows.remove(node.window)
        }

        let fullscreen = Set(visibleWorkspaces.compactMap { $0.fullscreen?.window })
        var writes: [FrameWrite] = []
        for (window, rect) in result.frames {
            let wasHidden = hiddenWindows.remove(window) != nil
            if assignedFrames[window] != rect {
                // A window in motion is at its last step, not at its target.
                let previous = motions.removeValue(forKey: window)?.shown ?? assignedFrames[window]
                if let node = nodes[window], let display = output(at: rect)?.id, node.displayID != display {
                    node.displayID = display
                    node.sizeChecks = 0
                }
                if let previous, !wasHidden, animates(window, from: previous, to: rect, fullscreen: fullscreen) {
                    motions[window] = Motion(from: previous, to: rect, start: now(), shown: previous)
                } else {
                    writes.append(previous?.size == rect.size ? .move(window, to: rect.origin) : .resize(window, to: rect))
                }
                assignedFrames[window] = rect
            }
        }
        backend.write(writes)
        scheduleSizeCheck()
        lastTiled = Set(result.frames.map(\.0)).subtracting(fullscreen)
        updateFrameClock()

        var zOrderDisturbed = false
        for pid in hiddenApps.intersection(windowsOnScreen.map(\.pid))
            .subtracting(behindArrival(result.frames)) {
            for (window, rect) in behind where window.pid == pid && temporarilyParked[window] == nil {
                temporarilyParked[window] = rect
                backend.setPosition(window, parkCorner)
            }
            unhide(pid: pid)
            verifyUnhidden(pid: pid)
            zOrderDisturbed = true
        }

        // Some apps focus a window when it's raised, and the focus event
        // schedules a relayout.
        if zOrderDisturbed || result.raised != lastRaised { raise(result) }
        showBars(result.bars)
        if current.name != reportedWorkspaceName {
            reportedWorkspaceName = current.name
            onWorkspaceChange(current.name)
        }
    }

    private var sizeCheckScheduled = false
    /// Until an app learns that its window is on another display (13 to 26 ms on
    /// macOS 15), it can cut a new size down to fit the old one. An app can also
    /// round a size, so shoji stops after these.
    private static let sizeCheckDelays = [0.02, 0.05, 0.1, 0.2]

    /// `appAnswered` checks the windows of a busy app, and `restoreParkedWindows`
    /// calls this for the ones it moves back.
    private func canCheckSize(_ node: WindowNode) -> Bool {
        node.sizeChecks != nil && temporarilyParked[node.window] == nil && !backend.isBusy(pid: node.window.pid)
    }

    private func scheduleSizeCheck() {
        guard !sizeCheckScheduled,
              let checks = nodes.values.filter(canCheckSize).compactMap(\.sizeChecks).min() else { return }
        sizeCheckScheduled = true
        scheduleAfter(Self.sizeCheckDelays[checks]) { [weak self] in
            guard let self else { return }
            self.sizeCheckScheduled = false
            self.checkSizes(self.nodes.values.filter(self.canCheckSize))
            self.scheduleSizeCheck()
        }
    }

    /// Sets the size again for each window that doesn't have it.
    private func checkSizes(_ unchecked: [WindowNode]) {
        var writes: [FrameWrite] = []
        for node in unchecked {
            guard let checks = node.sizeChecks, let target = assignedFrames[node.window], motions[node.window] == nil else {
                node.sizeChecks = nil
                continue
            }
            let frame = backend.frame(of: node.window)
            if frame == nil, backend.isBusy(pid: node.window.pid) { continue }
            if let frame, frame.differs(from: target, tolerance: 1) {
                writes.append(.resize(node.window, to: target))
                node.sizeChecks = checks + 1 < Self.sizeCheckDelays.count ? checks + 1 : nil
            } else {
                node.sizeChecks = nil
            }
        }
        backend.write(writes)
    }

    /// Call it when a window may have come to the front without shoji.
    private func raiseAgain() {
        lastRaised.removeAll()
        scheduleRelayout()
    }

    /// The floating windows that are wholly behind a focused tiled window.
    private func coveredFloats(_ layout: LayoutResult) -> Set<AXWindow> {
        let floats = visibleWorkspaces.flatMap(\.floating).map(\.window).filter(layout.raised.contains)
        guard !floats.isEmpty else { return [] }
        let focused = Set(visibleWorkspaces.compactMap { $0.focusedWindow?.window })
        let tiles = layout.frames.filter { focused.contains($0.0) }.map(\.1)
        return Set(floats.filter { float in
            guard !focused.contains(float), let frame = backend.frame(of: float) else { return false }
            return tiles.contains { $0.contains(frame) }
        })
    }

    private func raise(_ layout: LayoutResult) {
        // It would show for a moment before the raise of the window that covers it.
        let covered = coveredFloats(layout)
        for window in layout.raised where !covered.contains(window) {
            backend.raise(window)
        }
        // The focused output's window goes last; a raise makes a window
        // its app's key window.
        for output in outputs where output !== focusedOutput {
            if let focus = output.visible.focusedWindow, focus.isPlaced, !isCovered(output) {
                backend.raise(focus.window)
            }
        }
        if let focus = current.focusedWindow, focus.isPlaced ? !isCovered(focusedOutput) : fillsScreen(focus) {
            backend.raise(focus.window)
        }
        lastRaised = layout.raised
    }

    private func refreshBars() {
        guard barsEnabled else { return }
        showBars(Profiler.op("layout") { computeLayout().bars })
    }

    private var shownBars: [BarSpec] = []

    private func showBars(_ bars: [BarSpec]) {
        shownBars = bars
        guard barsEnabled else { return }
        Profiler.op("bars") { titleBars.update(bars: bars, config: config) }
    }

    /// Keeps an existing `stashedFrame`; the window may be parked, and then
    /// its frame is the corner.
    private func park(_ window: AXWindow) {
        hiddenWindows.insert(window)
        cancelMotion(window)
        assignedFrames[window] = nil
        if let node = nodes[window], node.nativeFullscreenDisplay != nil { return }
        if let node = nodes[window], node.parent == nil, node.stashedFrame == nil {
            // Without its frame, shoji couldn't move it back.
            guard let frame = temporarilyParked[window] ?? backend.frame(of: window) else { return }
            node.stashedFrame = frame
        }
        nodes[window]?.displayID = knownScreens.first { $0.full.contains(parkCorner) }?.id
        temporarilyParked[window] = nil
        backend.setPosition(window, parkCorner)
    }

    // MARK: - Animation (shoji extension)
    //
    // `assignedFrames` has a moving window's target from the start;
    // `Motion.shown` is the frame on screen.

    private struct Motion {
        let from: CGRect
        let to: CGRect
        let start: Date
        /// The frame of the last step.
        var shown: CGRect
        var isMove: Bool { from.size == to.size }
    }
    private var motions: [AXWindow: Motion] = [:]
    /// The windows the last pass tiled, not counting a fullscreen one.
    private var lastTiled: Set<AXWindow> = []
    private var stopFrameClock: (() -> Void)?
    var animatingForTests: Set<AXWindow> { Set(motions.keys) }

    /// Whether a window goes to its new frame in steps: only from one tile to
    /// another on the same display.
    private func animates(_ window: AXWindow, from: CGRect, to: CGRect,
                          fullscreen: Set<AXWindow>) -> Bool {
        config.animationDuration > 0 && lastTiled.contains(window) && !fullscreen.contains(window)
            && output(at: from).map { $0 === output(at: to) } ?? false
    }

    /// One step of each motion, at the fraction of `animationDuration` since it
    /// started. A late tick skips steps; it doesn't delay the end.
    func animationTick() {
        Profiler.op("animate") {
            let now = self.now()
            let duration = config.animationDuration
            backend.write(motions.compactMap { window, motion in
                step(window, motion, at: duration > 0 ? max(0, now.timeIntervalSince(motion.start) / duration) : 1)
            })
            updateFrameClock()
        }
    }

    /// The write for time fraction `t` of the motion, or nil if the frame is on
    /// screen already. The last step is the write that `applyLayout` makes
    /// without animation.
    private func step(_ window: AXWindow, _ motion: Motion, at t: Double) -> FrameWrite? {
        var frame = motion.to
        if t < 1 {
            // Cubic ease-out.
            let p = CGFloat(1 - pow(1 - t, 3))
            func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * p }
            let (from, to) = (motion.from, motion.to)
            frame = CGRect(x: mix(from.minX, to.minX), y: mix(from.minY, to.minY),
                           width: mix(from.width, to.width), height: mix(from.height, to.height))
        }
        if frame == motion.to {
            motions[window] = nil
        } else {
            guard frame != motion.shown else { return nil }
            motions[window]?.shown = frame
        }
        return motion.isMove ? .move(window, to: frame.origin) : .resize(window, to: frame)
    }

    /// The next pass starts from the frame on screen.
    private func cancelMotion(_ window: AXWindow) {
        guard let motion = motions.removeValue(forKey: window) else { return }
        assignedFrames[window] = motion.shown
        updateFrameClock()
    }

    private func updateFrameClock() {
        if motions.isEmpty {
            stopFrameClock?()
            stopFrameClock = nil
        } else if stopFrameClock == nil {
            stopFrameClock = startFrameClock { [weak self] in self?.animationTick() }
        }
    }

    // MARK: - Focus

    /// `unmanage` focuses the next window if this one had focus.
    private func unmanageIfDead(_ node: WindowNode) -> Bool {
        // Unlike an AX read, this check doesn't time out on a busy app.
        guard let id = node.windowID, !backend.isOSWindowAlive(id: id) else { return false }
        debugLog("focus: \(describe(node)) is a dead OS window; unmanaging instead")
        unmanage(window: node.window)
        return true
    }

    private func focus(node: WindowNode) {
        if unmanageIfDead(node) { return }
        guard let workspace = workspace(of: node) else {
            debugLog("focus: NO-OP; \(describe(node)) belongs to no workspace (orphaned node?)")
            return
        }
        if workspace !== current {
            guard isVisible(workspace) else {
                debugLog("focus: \(describe(node)) is on ws \(workspace.name), switching")
                switchTo(workspace: workspace, focusing: node)
                return
            }
            focusedOutput = output(of: workspace)
        }
        debugLog("focus: \(describe(node))\(node.minimized ? " (unminimizing)" : "")")
        workspace.recordFocus(node)
        unminimize(node)
        requestFocus(node.window)
        scheduleRelayout()
    }

    private func unminimize(_ node: WindowNode) {
        guard node.minimized else { return }
        backend.unminimize(node.window)
        node.minimized = false
    }

    // MARK: - Outputs

    private var visibleWorkspaces: [Workspace] { outputs.map(\.visible) }
    private var visibleWindows: [WindowNode] { visibleWorkspaces.flatMap(\.allWindows) }
    private var windowsOnScreen: Set<AXWindow> { Set(visibleWindows.map(\.window)) }
    private func isVisible(_ workspace: Workspace) -> Bool {
        outputs.contains { $0.visible === workspace }
    }
    private func hasVisibleWindows(_ pid: pid_t) -> Bool {
        visibleWindows.contains { $0.window.pid == pid }
    }
    private func isShown(_ window: AXWindow) -> Bool {
        guard let node = nodes[window], let ws = workspace(of: node) else { return false }
        return isVisible(ws)
    }
    private func output(of workspace: Workspace) -> Output { workspace.output ?? focusedOutput }

    private func neighborOutput(_ direction: Direction) -> Output? {
        let from = focusedOutput.frame
        func ahead(_ frame: CGRect) -> CGFloat {
            switch direction {
            case .left: return from.midX - frame.midX
            case .right: return frame.midX - from.midX
            case .up: return from.midY - frame.midY
            case .down: return frame.midY - from.midY
            }
        }
        func aside(_ frame: CGRect) -> CGFloat {
            direction.isHorizontal ? abs(frame.midY - from.midY) : abs(frame.midX - from.midX)
        }
        // i3: a display above isn't also to the right, wherever its center is.
        func isAligned(_ frame: CGRect) -> Bool {
            direction.isHorizontal ? frame.minY < from.maxY && from.minY < frame.maxY
                : frame.minX < from.maxX && from.minX < frame.maxX
        }
        return outputs.filter { $0 !== focusedOutput && ahead($0.frame) > 0 && isAligned($0.frame) }
            .min { (ahead($0.frame), aside($0.frame)) < (ahead($1.frame), aside($1.frame)) }
    }

    /// Wraps around at the ends. nil if there's no other item.
    private func neighbor<T: AnyObject>(of item: T, in ring: [T], offset: Int) -> T? {
        guard ring.count > 1, let index = ring.firstIndex(where: { $0 === item }) else { return nil }
        return ring[(index + offset + ring.count) % ring.count]
    }

    private func resolveOutput(_ target: OutputTarget) -> Output? {
        switch target {
        case .direction(let direction): return neighborOutput(direction)
        case .next: return neighbor(of: focusedOutput, in: outputs, offset: 1)
        case .previous: return neighbor(of: focusedOutput, in: outputs, offset: -1)
        case .named(let name):
            switch name.lowercased() {
            case "current": return focusedOutput
            case "primary": return outputs.first
            default: return outputs.first { $0.name.lowercased() == name.lowercased() }
            }
        }
    }

    private func focusOutput(_ output: Output) {
        guard output !== focusedOutput else { return }
        focusedOutput = output
        if let node = current.focusedWindow {
            focus(node: node)
        } else {
            requestFallbackFocus()
            scheduleRelayout()
        }
    }

    private func setOutput(of workspace: Workspace, to output: Output) {
        let old = workspace.output
        workspace.output = output
        guard old !== output else { return }
        for node in workspace.floating { moveFloating(node, to: output, from: old) }
    }

    /// Moves a floating window to the same place on another display, whether its
    /// frame is on screen or saved. `appAnswered` moves the window of a busy app.
    private func moveFloating(_ node: WindowNode, to output: Output, from old: Output? = nil) {
        func placed(_ frame: CGRect) -> CGRect { self.placed(frame, on: output, from: old) }
        let window = node.window
        let isParked = node.stashedFrame != nil || temporarilyParked[window] != nil
        node.stashedFrame = node.stashedFrame.map(placed)
        temporarilyParked[window] = temporarilyParked[window].map(placed)
        if let frame = node.preFullscreenFrame {
            node.preFullscreenFrame = placed(frame)
            return
        }
        guard !isParked, node.nativeFullscreenDisplay == nil, let frame = backend.frame(of: window), placed(frame) != frame else { return }
        backend.setFrame(window, placed(frame))
    }

    /// The frame at the same place on `output`, made to fit, if its center is on
    /// another display. `old` is for a frame on a display that is gone, whose
    /// coordinates `output` can have now.
    private func placed(_ frame: CGRect, on output: Output, from old: Output? = nil) -> CGRect {
        guard let source = self.output(at: frame) ?? old else { return frame }
        let isOldGone = old.map { old in !outputs.contains { $0 === old } } ?? false
        guard source !== output || isOldGone else { return frame }
        let (from, to) = (source.frame, output.frame)
        let size = CGSize(width: min(frame.width, to.width), height: min(frame.height, to.height))
        let x = to.minX + (frame.midX - from.minX) / from.width * to.width - size.width / 2
        let y = to.minY + (frame.midY - from.minY) / from.height * to.height - size.height / 2
        return CGRect(x: min(max(x, to.minX), to.maxX - size.width).rounded(),
                      y: min(max(y, to.minY), to.maxY - size.height).rounded(),
                      width: size.width, height: size.height)
    }

    /// The display that has the center of the frame.
    private func output(at frame: CGRect) -> Output? { outputs.first { $0.frame.contains(frame.center) } }

    /// Put `target` on `output`, and pass `extra` to `retireOrPark` too.
    /// `retireOrPark` hides or parks the apps whose windows leave or arrive,
    /// and `applyLayout` unhides the hidden ones once their frames are set, so
    /// no window moves in view.
    private func show(_ target: Workspace, on output: Output, alsoRetiring extra: pid_t? = nil) {
        var pids = Set<pid_t>()
        if let extra { pids.insert(extra) }
        let old = output.visible
        if old !== target {
            output.visible = target
            setOutput(of: target, to: output)
            // Park the windows in front last, so the ones behind aren't seen.
            parkUntilHidden(backToFront(old))
            pids.formUnion(old.allWindows.map { $0.window.pid })
            for node in target.allWindows where hiddenWindows.contains(node.window) {
                pids.insert(node.window.pid)
            }
            for node in old.allWindows {
                hiddenWindows.insert(node.window)
                cancelMotion(node.window)
            }
            // i3: an empty workspace that isn't shown is removed.
            if old.isEmpty {
                workspaces.removeAll { $0 === old }
            }
        }
        // The frontmost app goes last. When it hides, macOS activates the next
        // app in front, which could be one this loop has yet to hide.
        let front = backend.frontmostPid()
        for pid in pids.sorted(by: { ($0 == front ? 1 : 0, $0) < ($1 == front ? 1 : 0, $1) }) {
            retireOrPark(pid: pid, leaving: output)
        }
    }

    /// Hide an app whose windows leave `output`, or park those windows if
    /// another output shows the app. Windows on `output`'s new workspace don't
    /// count; `applyLayout` unhides the app once they're in place.
    private func retireOrPark(pid: pid_t, leaving output: Output?) {
        let elsewhere = outputs.filter { $0 !== output }.flatMap { $0.visible.allWindows }
        guard elsewhere.contains(where: { $0.window.pid == pid }) else {
            retire(pid: pid)
            return
        }
        parkWindowsOffScreen(of: pid)
    }

    /// i3 `move workspace to output`: focus moves with the workspace.
    private func moveWorkspace(_ workspace: Workspace, to output: Output) {
        guard let source = workspace.output, source !== output else { return }
        let replacement = workspaces.first { $0.output === source && $0 !== workspace }
            ?? makeWorkspace(on: source)
        let oldStandIn = standIn
        standIn = nil
        source.visible = replacement
        show(workspace, on: output, alsoRetiring: oldStandIn)
        focusedOutput = output
        debugLog("move workspace: \(workspace.name) -> \(output.name); \(source.name) shows \(replacement.name)")
        beginArrival()
        applyLayout()
        requestFocusOnCurrentWorkspace()
        log("workspace \(workspace.name) moved to output \(output.name)")
    }

    private static func assignedOutput(for name: String, config: Config, outputs: [Output]) -> Output? {
        guard let assignment = config.workspaceOutputs.first(where: { $0.workspace == name }) else { return nil }
        for wanted in assignment.outputs.map({ $0.lowercased() }) {
            if wanted == "primary" { return outputs.first }
            if let output = outputs.first(where: { $0.name.lowercased() == wanted }) { return output }
        }
        return nil
    }

    private func assignedOutput(for name: String) -> Output? {
        Self.assignedOutput(for: name, config: config, outputs: outputs)
    }

    /// The first unused workspace assigned to the display, else the lowest
    /// free number that isn't assigned to another connected display.
    private static func firstWorkspaceName(for output: Output, config: Config, outputs: [Output],
                                           taken: [String]) -> String {
        func home(_ name: String) -> Output? { assignedOutput(for: name, config: config, outputs: outputs) }
        if let assigned = config.workspaceOutputs.map(\.workspace)
            .first(where: { !taken.contains($0) && home($0) === output }) {
            return assigned
        }
        var n = 1
        while taken.contains(String(n)) || home(String(n)).map({ $0 !== output }) ?? false { n += 1 }
        return String(n)
    }

    private func makeWorkspace(on output: Output) -> Workspace {
        let name = Self.firstWorkspaceName(for: output, config: config, outputs: outputs,
                                           taken: workspaces.map(\.name))
        return addWorkspace(named: name, on: output)
    }

    private func addWorkspace(named name: String, on output: Output) -> Workspace {
        let workspace = Workspace(name: name, layout: config.defaultLayout)
        workspace.output = output
        workspaces.append(workspace)
        workspaces.sort { $0.sortKey < $1.sortKey }
        return workspace
    }

    func screensChanged() {
        let infos = screens()
        guard !infos.isEmpty else { return }
        knownScreens = infos
        parkCorner = hiddenCornerPoint(for: infos)
        let focusedWorkspace = current
        var kept: [Output] = []
        var added: [Output] = []
        for info in infos {
            if let output = outputs.first(where: { $0.id == info.id }) {
                output.frame = info.frame
                output.name = info.name
                kept.append(output)
            } else {
                let output = Output(info, visible: Workspace(name: "", layout: config.defaultLayout))
                kept.append(output)
                added.append(output)
            }
        }
        let gone = outputs.filter { output in !kept.contains { $0 === output } }
        outputs = kept.sorted(by: Output.isBefore)
        if !outputs.contains(where: { $0 === focusedOutput }) { focusedOutput = outputs[0] }
        let survivor = outputs[0]
        for output in gone {
            log("output \(output.name) disconnected: its workspaces move to \(survivor.name)")
            let shown = output.visible
            for ws in workspaces where ws.output === output { setOutput(of: ws, to: survivor) }
            // This saves the frame of a floating window before the hide.
            parkUntilHidden(backToFront(shown))
            for node in shown.allWindows { hiddenWindows.insert(node.window) }
            for pid in Set(shown.allWindows.map { $0.window.pid }) { retireOrPark(pid: pid, leaving: nil) }
            if shown.isEmpty { workspaces.removeAll { $0 === shown } }
        }
        for output in added {
            populate(output)
            log("output \(output.name) connected, showing workspace \(output.visible.name)")
        }
        // i3: focus stays on the workspace that had it.
        if let home = focusedWorkspace.output, home.visible === focusedWorkspace,
           outputs.contains(where: { $0 === home }) {
            focusedOutput = home
        }
        // The frames, and the corner the hidden windows are in, were set for the
        // old displays.
        assignedFrames.removeAll()
        for node in nodes.values { node.displayID = nil }
        motions.removeAll()
        lastRaised.removeAll()
        for window in hiddenWindows
        where !backend.isAppHidden(pid: window.pid) && nodes[window]?.nativeFullscreenDisplay == nil {
            backend.setPosition(window, parkCorner)
        }
        applyLayout()
        if let node = current.focusedWindow { requestFocus(node.window) }
    }

    /// i3: the workspaces assigned to a display move to it when it connects.
    private func populate(_ output: Output) {
        let assigned = workspaces.filter { $0.output !== output && assignedOutput(for: $0.name) === output }
        let shown = assigned.filter { ws in outputs.contains { $0.visible === ws } }
        for ws in assigned where !shown.contains(where: { $0 === ws }) { setOutput(of: ws, to: output) }
        for ws in shown {
            guard let source = ws.output else { continue }
            source.visible = workspaces.first { $0.output === source && $0 !== ws } ?? makeWorkspace(on: source)
            show(ws, on: output)
        }
        guard shown.isEmpty else { return }
        if let first = workspaces.first(where: { $0.output === output }) {
            show(first, on: output)
        } else {
            output.visible = makeWorkspace(on: output)
        }
    }

    /// After wake with an external display, the last screen-parameters
    /// notification can come before the displays have their final frames, so
    /// the sweep re-reads them. Returns true if they changed.
    @discardableResult
    private func refreshScreensIfChanged() -> Bool {
        let infos = screens()
        guard !infos.isEmpty, infos != knownScreens else { return false }
        log("displays changed without notice: re-reading outputs")
        screensChanged()
        return true
    }

    // MARK: - Workspaces

    /// Creates the workspace if there's none with this name.
    private func workspaceNamed(_ name: String) -> Workspace {
        // i3: a new workspace opens on its assigned output, or the focused one
        workspaces.first { $0.name == name }
            ?? addWorkspace(named: name, on: assignedOutput(for: name) ?? focusedOutput)
    }

    private func resolve(_ target: WorkspaceTarget, forMove: Bool) -> Workspace? {
        var onFocusedOutput: [Workspace] { workspaces.filter { $0.output === focusedOutput } }
        switch target {
        case .named(let name):
            if name == current.name && !forMove && config.workspaceAutoBackAndForth,
               let previous = previousWorkspaceName {
                return workspaceNamed(previous)
            }
            return workspaceNamed(name)
        case .next: return neighbor(of: current, in: workspaces, offset: 1)
        case .previous: return neighbor(of: current, in: workspaces, offset: -1)
        case .nextOnOutput: return neighbor(of: current, in: onFocusedOutput, offset: 1)
        case .previousOnOutput: return neighbor(of: current, in: onFocusedOutput, offset: -1)
        case .backAndForth: return previousWorkspaceName.map(workspaceNamed)
        }
    }

    /// i3: a workspace is shown on its own output, and focus goes with it.
    private func switchTo(workspace target: Workspace, focusing: WindowNode? = nil) {
        guard target !== current else {
            if let node = focusing { focus(node: node) }
            return
        }
        if let node = focusing ?? target.focusedWindow, unmanageIfDead(node) {
            // `unmanage` drops a workspace that this leaves empty.
            switchTo(workspace: workspaceNamed(target.name))
            return
        }
        let old = current
        let destination = output(of: target)
        previousWorkspaceName = old.name
        focusedOutput = destination
        // Clear `standIn` before `show`, so `retireOrPark` hides that app and
        // its parked windows move back while it's hidden.
        let oldStandIn = standIn
        standIn = nil

        let focusNode = focusing ?? target.focusedWindow
        if let node = focusNode {
            target.recordFocus(node)
        } else {
            // Focus Finder before any hide, so macOS doesn't pick the next
            // frontmost app.
            requestFallbackFocus()
        }
        show(target, on: destination, alsoRetiring: oldStandIn)
        beginArrival()
        debugLog("switch: \(old.name) -> \(target.name) on \(destination.name), hid \(hiddenApps.count) app(s), focusing \(focusNode.map(describe) ?? "nothing (Finder fallback)")")
        applyLayout()

        // Focus last, once the window is in position.
        if let node = focusNode {
            unminimize(node)
            requestFocus(node.window)
        }
        log("workspace: \(target.name)")
    }

    /// Moves the node to the same layer (tiled or floating) of another workspace.
    private func transfer(_ node: WindowNode, from old: Workspace, to destination: Workspace) {
        let wasTiled = node.parent != nil
        old.remove(node)
        if old.fullscreen === node { old.fullscreen = nil }
        if wasTiled {
            insertIntoTree(node, workspace: destination)
        } else {
            destination.floating.append(node)
        }
    }

    /// If the destination is on screen and `takingFocus` is false, focus stays on
    /// this workspace, as in i3, unless the move leaves it empty.
    private func moveFocused(to destination: Workspace, takingFocus: Bool = false) {
        guard let node = current.focusedWindow, destination !== current, !unmanageIfDead(node) else {
            // `resolve` can have made it for this move.
            if destination.isEmpty, !isVisible(destination) { workspaces.removeAll { $0 === destination } }
            return
        }
        // In macOS fullscreen, it can only leave the screen if its app hides.
        let pid = node.window.pid
        if node.nativeFullscreenDisplay != nil,
           isVisible(destination) || isHideResistant(pid) || visibleWindows.contains(where: { $0 !== node && $0.window.pid == pid }) {
            debugLog("move: NO-OP; \(describe(node)) is in macOS fullscreen and can't leave its display")
            if destination.isEmpty, !isVisible(destination) { workspaces.removeAll { $0 === destination } }
            return
        }

        transfer(node, from: current, to: destination)

        // i3: the moved container becomes the destination's focused container.
        destination.recordFocus(node)

        if isVisible(destination) {
            cancelMotion(node.window)
            assignedFrames[node.window] = nil
        } else {
            park(node.window)
            expectedFallout.insert(node.window.pid)
        }
        if node.parent == nil { moveFloating(node, to: output(of: destination)) }
        if isVisible(destination), takingFocus || current.isEmpty {
            focus(node: node)
        } else if let next = current.focusedWindow {
            focus(node: next)
        } else {
            requestFallbackFocus()
            scheduleRelayout()
        }

        // Focus moved first, so macOS doesn't pick the next frontmost app.
        retireIfOffScreen(pid: node.window.pid)
    }

    // MARK: - Command dispatch

    func handle(_ command: Command) {
        Profiler.span("command:\(Profiler.commandKind("\(command)"))", label: "'\(command)'") {
            handleNow(command)
        }
    }

    private func handleNow(_ command: Command) {
        debugLog("command: '\(command)' (ws \(current.name), focused \(describeFocus()))")
        defer { dumpState() }
        appSwitch = nil
        switch command {
        case .focus(let direction): focusDirection(direction)
        case .move(let direction): moveDirection(direction)
        case .split(let arg): split(arg)
        case .layout(let arg): setLayout(arg)
        case .resize(let arg): resize(arg)
        case .workspace(let target):
            if let workspace = resolve(target, forMove: false) { switchTo(workspace: workspace) }
        case .moveToWorkspace(let target):
            if let workspace = resolve(target, forMove: true) { moveFocused(to: workspace) }
        case .focusOutput(let target):
            if let output = resolveOutput(target) { focusOutput(output) }
        case .moveToOutput(let target):
            if let output = resolveOutput(target) { moveFocused(to: output.visible) }
        case .moveWorkspaceToOutput(let target):
            if let output = resolveOutput(target) { moveWorkspace(current, to: output) }
        case .floatingToggle: floatingToggle()
        case .focusModeToggle: focusModeToggle()
        case .fullscreenToggle: fullscreenToggle()
        case .exec(let shellCommand): runShellCommand(shellCommand)
        case .kill:
            if let node = current.focusedWindow { backend.close(node.window) }
        case .rename: startRename()
        case .reload: reloadConfig()
        case .exit: shutdown()
        }
    }

    private func focusDirection(_ direction: Direction) {
        guard let leaf = current.focusedWindow else {
            debugLog("focus \(direction.rawValue): NO-OP; no focused window on ws \(current.name)")
            return
        }
        guard leaf.parent != nil else {
            // Unlike i3, go to the tiled tree; a focused floating window is
            // often an app's invisible helper window.
            if let tiled = focusedLeaf(of: current.root) {
                debugLog("focus \(direction.rawValue): escaping floating \(describe(leaf)) -> tiled \(describe(tiled))")
                focus(node: tiled)
            } else {
                debugLog("focus \(direction.rawValue): NO-OP; floating focus and no tiled windows")
            }
            return
        }
        var node: Node = leaf
        while let parent = node.parent {
            if parent.layout.isHorizontal == direction.isHorizontal,
               let index = parent.index(of: node) {
                let next = index + direction.delta
                if parent.children.indices.contains(next),
                   let target = focusedLeaf(of: parent.children[next]) {
                    debugLog("focus \(direction.rawValue): \(describe(leaf)) -> \(describe(target))")
                    focus(node: target)
                    return
                }
            }
            node = parent
        }
        if let output = neighborOutput(direction) {
            debugLog("focus \(direction.rawValue): \(describe(leaf)) is at the edge; crossing to \(output.name)")
            focusOutput(output)
            return
        }
        debugLog("focus \(direction.rawValue): NO-OP; \(describe(leaf)) is at the edge")
    }

    private func moveDirection(_ direction: Direction) {
        guard let leaf = current.focusedWindow, let oldParent = leaf.parent else { return }
        var node: Node = leaf
        while let parent = node.parent {
            if parent.layout.isHorizontal == direction.isHorizontal,
               let index = parent.index(of: node) {
                let next = index + direction.delta
                if parent.children.indices.contains(next) {
                    let neighbor = parent.children[next]
                    if node === leaf, let container = neighbor as? ContainerNode {
                        // i3: move into the neighboring container.
                        container.insert(leaf, at: direction.delta > 0 ? 0 : container.children.count)
                    } else if node === leaf {
                        parent.insert(leaf, at: next)
                    } else {
                        // Pull the window out of its subtree, next to the ancestor.
                        parent.insert(leaf, at: direction.delta > 0 ? next : next + 1)
                    }
                    finishMove(leaf, oldParent: oldParent)
                    return
                } else if node !== leaf {
                    // At the edge of an ancestor, move the window up to its level.
                    parent.insert(leaf, at: direction.delta > 0 ? parent.children.count : 0)
                    finishMove(leaf, oldParent: oldParent)
                    return
                }
            }
            node = parent
        }
        // i3: at the workspace edge, move to the display in that direction.
        if let output = neighborOutput(direction) {
            moveFocused(to: output.visible, takingFocus: true)
            return
        }
        let root = current.root
        guard !(leaf.parent === root && root.layout.isHorizontal == direction.isHorizontal) else {
            debugLog("move \(direction.rawValue): NO-OP; \(describe(leaf)) is at the edge")
            return
        }
        // i3: with no split on this axis, wrap the root's children and re-orient it.
        guard !(root.children.count == 1 && root.children.first === leaf) else { return }
        let wrapper = ContainerNode(layout: root.layout)
        for child in root.children { wrapper.insert(child, weight: child.weight) }
        root.layout = .split(horizontal: direction.isHorizontal)
        root.insert(wrapper)
        root.insert(leaf, at: direction.delta > 0 ? root.children.count : 0)
        cleanupTree(startingAt: wrapper, root: root)
        finishMove(leaf, oldParent: oldParent)
    }

    private func finishMove(_ leaf: WindowNode, oldParent: ContainerNode) {
        cleanupTree(startingAt: oldParent, root: current.root)
        if let parent = leaf.parent {
            cleanupTree(startingAt: parent, root: current.root)
        }
        setFocusPath(to: leaf)
        scheduleRelayout()
    }

    /// i3 `split h|v`: wrap the focused window in a new container.
    private func split(_ arg: SplitArg) {
        guard let leaf = current.focusedWindow, let parent = leaf.parent else { return }
        let layout: LayoutKind
        switch arg {
        case .horizontal: layout = .splitH
        case .vertical: layout = .splitV
        case .toggle: layout = .split(horizontal: !parent.layout.isHorizontal)
        }
        // i3: a split with one child is re-oriented instead.
        if parent.children.count == 1, parent.layout.isSplit {
            parent.layout = layout
        } else {
            let container = ContainerNode(layout: layout)
            let index = parent.index(of: leaf) ?? 0
            parent.insert(container, at: index, weight: leaf.weight)
            container.insert(leaf)
            parent.markFocused(container)
        }
        refreshBars()
    }

    /// i3 `layout ...`: change the layout of the focused window's container.
    private func setLayout(_ arg: LayoutArg) {
        guard let leaf = current.focusedWindow, let parent = leaf.parent else { return }
        switch arg {
        case .tabbed: parent.layout = .tabbed
        case .stacked: parent.layout = .stacked
        case .splitH: parent.layout = .splitH
        case .splitV: parent.layout = .splitV
        case .toggleSplit: parent.layout = .split(horizontal: parent.layout != .splitH)
        }
        scheduleRelayout()
    }

    private func fullscreenToggle() {
        guard let node = current.focusedWindow else { return }
        guard node.nativeFullscreenDisplay == nil else {
            debugLog("fullscreen: NO-OP; \(describe(node)) is in macOS fullscreen")
            return
        }
        if current.fullscreen === node {
            current.fullscreen = nil
        } else {
            if node.parent == nil, node.preFullscreenFrame == nil {
                guard let frame = backend.frame(of: node.window) else {
                    debugLog("fullscreen: NO-OP; can't read the frame of \(describe(node))")
                    return
                }
                node.preFullscreenFrame = frame
            }
            current.fullscreen = node
        }
        scheduleRelayout()
    }

    private func floatingToggle() {
        guard let node = current.focusedWindow else { return }
        let wasTiled = node.parent != nil
        current.remove(node)
        if wasTiled {
            current.floating.append(node)
            current.recordFocus(node)
            let screen = focusedOutput.frame
            let size = CGSize(width: screen.width * 0.6, height: screen.height * 0.6)
            let frame = CGRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                               width: size.width, height: size.height)
            cancelMotion(node.window)
            if current.fullscreen === node {
                // The window gets this frame when fullscreen ends.
                node.preFullscreenFrame = frame
            } else if node.nativeFullscreenDisplay != nil {
                node.stashedFrame = frame
            } else {
                backend.setFrame(node.window, frame)
            }
            assignedFrames[node.window] = nil
        } else {
            node.preFullscreenFrame = nil
            node.stashedFrame = nil
            insertIntoTree(node, workspace: current)
            setFocusPath(to: node)
        }
        scheduleRelayout()
    }

    private func focusModeToggle() {
        if current.floatingHasFocus {
            if let tiled = focusedLeaf(of: current.root) { focus(node: tiled) }
        } else if let floating = current.focusedFloating ?? current.floating.last {
            focus(node: floating)
        }
    }

    // MARK: - Resize

    /// `resize` does nothing if it would shrink a floating window below this
    /// many points along an axis that it changes, or a split's child below
    /// `minimumExtent(of:horizontal:)`.
    static let minimumTileExtent: CGFloat = 100

    private func resize(_ arg: ResizeArg) {
        guard let leaf = current.focusedWindow else { return }
        guard current.fullscreen == nil else {
            debugLog("resize: NO-OP; ws \(current.name) has a fullscreen window")
            return
        }
        if leaf.parent == nil {
            resizeFloating(leaf, arg)
        } else {
            resizeTiled(leaf, arg)
        }
    }

    private func resizeTiled(_ leaf: WindowNode, _ arg: ResizeArg) {
        let extents = LayoutEngine(config: config, globalFocus: nil)
            .compute(workspace: current, screen: output(of: current).frame).splitExtentPoints
        var changes: [(split: ContainerNode, weights: [CGFloat])] = []
        switch arg {
        case .change(let direction, let grow, let px, let ppt):
            guard let target = resizeTarget(from: leaf, horizontal: direction.isHorizontal, edge: direction.edge),
                  let extent = extents[ObjectIdentifier(target.split)], extent > 0 else {
                debugLog("resize: NO-OP; no split on the \(direction.rawValue) axis above \(describe(leaf))")
                return
            }
            let fraction = (ppt.map { $0 / 100 } ?? px / extent) * (grow ? 1 : -1)
            guard let weights = resizedWeights(of: target.split, growing: target.node, by: fraction,
                                               from: target.sibling, extentPoints: extent) else {
                debugLog("resize: NO-OP; a window would end below \(Self.minimumTileExtent) points")
                return
            }
            changes.append((target.split, weights))
        case .set(let width, let height):
            for (amount, horizontal) in [(width, true), (height, false)] {
                guard let amount, let target = resizeTarget(from: leaf, horizontal: horizontal, edge: nil),
                      let extent = extents[ObjectIdentifier(target.split)], extent > 0 else { continue }
                let requested = amount.unit == .ppt ? amount.value / 100 : amount.value / extent
                let fraction = target.node.weight / target.split.totalWeight
                guard let weights = resizedWeights(of: target.split, growing: target.node, by: requested - fraction,
                                                   from: nil, extentPoints: extent) else {
                    debugLog("resize: NO-OP; a window would end below \(Self.minimumTileExtent) points")
                    return
                }
                changes.append((target.split, weights))
            }
        }
        for (split, weights) in changes {
            for (child, weight) in zip(split.children, weights) { child.weight = weight }
        }
        if !changes.isEmpty { scheduleRelayout() }
    }

    private func resizeTarget(from leaf: WindowNode, horizontal: Bool, edge: Direction?)
        -> (node: Node, split: ContainerNode, sibling: Node?)? {
        let layout = LayoutKind.split(horizontal: horizontal)
        var node: Node = leaf
        while let parent = node.parent {
            if parent.layout == layout, let index = parent.index(of: node) {
                if let edge {
                    let next = index + edge.delta
                    if parent.children.indices.contains(next) { return (node, parent, parent.children[next]) }
                } else if parent.children.count >= 2 {
                    return (node, parent, nil)
                }
            }
            node = parent
        }
        return nil
    }

    /// The weights after `node` grows by `fraction` of the split, taken evenly
    /// from the other children or from `sibling`; nil if a child it shrinks
    /// would end below `minimumExtent(of:horizontal:)`.
    private func resizedWeights(of split: ContainerNode, growing node: Node, by fraction: CGFloat,
                                from sibling: Node?, extentPoints: CGFloat) -> [CGFloat]? {
        let children = split.children
        let total = split.totalWeight
        let donors = sibling.map { [$0] } ?? children.filter { $0 !== node }
        let step = quantizedWeight(fraction * total / CGFloat(donors.count))
        let weights = children.map { child in
            if child === node { return child.weight + step * CGFloat(donors.count) }
            return donors.contains { $0 === child } ? child.weight - step : child.weight
        }
        let horizontal = split.layout == .splitH
        for (child, weight) in zip(children, weights)
        where weight < child.weight && extentPoints * weight / total < minimumExtent(of: child, horizontal: horizontal) {
            return nil
        }
        return weights
    }

    /// `minimumTileExtent` times the largest number of windows that are side
    /// by side along the axis inside `node`.
    private func minimumExtent(of node: Node, horizontal: Bool) -> CGFloat {
        guard let container = node as? ContainerNode, !container.children.isEmpty else {
            return Self.minimumTileExtent
        }
        let minimums = container.children.map { minimumExtent(of: $0, horizontal: horizontal) }
        let dividesAxis = container.layout == .split(horizontal: horizontal)
        return dividesAxis ? minimums.reduce(0, +) : minimums.max() ?? Self.minimumTileExtent
    }

    private func resizeFloating(_ node: WindowNode, _ arg: ResizeArg) {
        guard node.nativeFullscreenDisplay == nil, backend.isResizable(node.window), let original = backend.frame(of: node.window) else { return }
        var frame = original
        switch arg {
        case .change(let direction, let grow, let px, _):
            let amount = grow ? px : -px
            switch direction {
            case .width, .right: frame.size.width += amount
            case .left: frame.origin.x -= amount; frame.size.width += amount
            case .height, .down: frame.size.height += amount
            case .up: frame.origin.y -= amount; frame.size.height += amount
            }
        case .set(let width, let height):
            let screen = output(of: current).frame
            if let width {
                frame.size.width = width.unit == .ppt ? screen.width * width.value / 100 : width.value
            }
            if let height {
                frame.size.height = height.unit == .ppt ? screen.height * height.value / 100 : height.value
            }
        }
        // `CGRect.width` is the absolute value, so compare `size.width`.
        let minimum = Self.minimumTileExtent
        let shrinksBelowMinimum = (frame.size.width < original.size.width && frame.size.width < minimum)
            || (frame.size.height < original.size.height && frame.size.height < minimum)
        guard !shrinksBelowMinimum else {
            debugLog("resize: NO-OP; floating \(describe(node)) would end below \(minimum) points")
            return
        }
        guard frame != original else { return }
        backend.setFrame(node.window, frame)
        // An app can set a size other than the one requested, at the requested
        // position. Then move the window so the edge the command didn't move
        // stays put.
        guard let actual = backend.frame(of: node.window), actual.size != frame.size else { return }
        var origin = actual.origin
        if frame.minX != original.minX { origin.x = original.maxX - actual.width }
        if frame.minY != original.minY { origin.y = original.maxY - actual.height }
        if origin != actual.origin { backend.setPosition(node.window, origin) }
    }

    // MARK: - Rename (shoji extension)

    private func startRename() {
        guard let node = current.focusedWindow else { return }
        hotkeys.suspended = true
        let finish: (String?) -> Void = { [weak self] result in
            guard let self else { return }
            self.hotkeys.suspended = false
            if let title = result {
                node.customTitle = title.isEmpty ? nil : title
            }
            self.requestFocus(node.window)
            self.refreshBars()
        }
        let initial = node.customTitle ?? node.formattedTitle(config.titleFormat)
        if titleBars.beginRename(for: node, initial: initial, config: config, completion: finish) {
            return
        }
        let rect = backend.frame(of: node.window) ?? focusedOutput.frame
        renamePrompt.show(over: rect, initial: initial, config: config, completion: finish)
    }

    // MARK: - Debug tracing

    private func describe(_ node: WindowNode) -> String {
        let title = node.displayTitle.count > 24
            ? String(node.displayTitle.prefix(21)) + "..." : node.displayTitle
        let id = node.windowID.map(String.init) ?? "?"
        return "'\(title)'(#\(id) pid \(node.window.pid))"
    }

    private func describeFocus() -> String {
        guard let node = current.focusedWindow else { return "none" }
        return describe(node) + (current.floatingHasFocus ? " FLOATING" : "")
    }

    // MARK: - Invariants
    //
    // What every command must leave true once a scheduled relayout has run.
    // They needn't be true while shoji settles after wake.

    /// Changes nothing. It reads shoji's state, and for a window in macOS fullscreen
    /// whether it's on screen.
    func invariantViolations() -> [String] {
        var bad: [String] = []
        func check(_ ok: Bool, _ message: @autoclosure () -> String) {
            if !ok { bad.append(message()) }
        }
        func label(_ window: AXWindow) -> String {
            nodes[window].map(describe) ?? "window(pid \(window.pid))"
        }

        check(workspaces.contains { $0 === current }, "current workspace '\(current.name)' is not in the workspace list")
        check(outputs.contains { $0 === focusedOutput }, "the focused output is not in the output list")
        for output in outputs {
            check(workspaces.contains { $0 === output.visible },
                  "output \(output.name) shows '\(output.visible.name)', which is not in the workspace list")
            check(output.visible.output === output,
                  "output \(output.name) shows '\(output.visible.name)', which belongs to another output")
        }
        check(Set(outputs.map { ObjectIdentifier($0.visible) }).count == outputs.count,
              "a workspace is shown on two outputs")
        for ws in workspaces {
            check(ws.output.map { home in outputs.contains { $0 === home } } ?? false,
                  "ws \(ws.name) belongs to no output")
        }

        for ws in workspaces {
            var seen: [WindowNode] = []
            func walk(_ node: Node, parent: ContainerNode?) {
                check(node.parent === parent, "ws \(ws.name): node has a stale parent pointer")
                switch node {
                case let w as WindowNode:
                    check(!seen.contains { $0 === w }, "ws \(ws.name): \(describe(w)) appears twice in the tree")
                    seen.append(w)
                case let c as ContainerNode:
                    check(!c.children.isEmpty || c === ws.root,
                          "ws \(ws.name): empty container left in the tree")
                    for child in c.children { walk(child, parent: c) }
                default: break
                }
            }
            walk(ws.root, parent: nil)

            for node in ws.floating {
                check(node.parent == nil, "ws \(ws.name): floating \(describe(node)) still has a tree parent")
            }
            if let fs = ws.fullscreen {
                check(ws.allWindows.contains { $0 === fs },
                      "ws \(ws.name): fullscreen node is not on this workspace")
            }
            check(ws.isEmpty || ws.focusedWindow != nil,
                  "ws \(ws.name): has \(ws.allWindows.count) window(s) but no focused window")
            if let focus = ws.focusedWindow {
                check(ws.allWindows.contains { $0 === focus },
                      "ws \(ws.name): focused window is not on this workspace")
            }
        }

        for (window, node) in nodes {
            let owners = workspaces.filter { ws in ws.allWindows.contains { $0 === node } }
            check(owners.count == 1,
                  "\(describe(node)) belongs to \(owners.count) workspaces (\(owners.map(\.name).joined(separator: ",")))")
            check(node.window == window, "nodes[] key disagrees with the node's own window handle")
        }
        for window in hiddenWindows {
            check(nodes[window] != nil, "hiddenWindows holds an unmanaged window")
        }
        for window in assignedFrames.keys {
            check(nodes[window] != nil, "assignedFrames holds an unmanaged window")
        }

        let visible = windowsOnScreen
        for window in visible {
            check(!hiddenWindows.contains(window),
                  "\(label(window)) is on the visible workspace but marked hidden")
            check(temporarilyParked[window] == nil || appearing.contains(window.pid),
                  "\(label(window)) is on the visible workspace but at parkCorner")
        }
        for node in visibleWindows {
            guard let display = node.nativeFullscreenDisplay, let output = outputs.first(where: { $0.id == display }) else { continue }
            check(output.visible.allWindows.contains { $0 === node },
                  "\(describe(node)) is in macOS fullscreen on \(output.name), but its workspace is on another display")
        }
        for (window, motion) in motions {
            check(nodes[window]?.parent != nil && visible.contains(window) && !hiddenWindows.contains(window),
                  "\(label(window)) is in motion but is not a tiled window on screen")
            check(assignedFrames[window] == motion.to,
                  "\(label(window)) is in motion toward a frame shoji did not assign")
        }
        for window in temporarilyParked.keys {
            check(nodes[window] != nil, "temporarilyParked holds an unmanaged window")
            check(heldHides[window.pid] != nil || pendingHides.contains(window.pid) || appearing.contains(window.pid),
                  "\(label(window)) is at parkCorner, but its app is not being hidden or unhidden")
        }
        for window in nodes.keys where !visible.contains(window) {
            check(hiddenWindows.contains(window),
                  "\(label(window)) is off-workspace but neither parked nor hidden")
        }
        let visiblePids = Set(visible.map(\.pid))
        let waiting = behindArrival(computeLayout().frames)
        for pid in hiddenApps {
            check(!visiblePids.contains(pid) || waiting.contains(pid),
                  "pid \(pid) is recorded hidden but has windows on the visible workspace")
        }
        for pid in Set(nodes.keys.map(\.pid)) where !visiblePids.contains(pid) {
            check(hiddenApps.contains(pid) || pendingHides.contains(pid) || refusedHide.contains(pid)
                    || heldHides[pid] != nil,
                  "pid \(pid) has no windows on the visible workspace but was never retired")
        }
        if let pid = standIn {
            check(!hiddenApps.contains(pid) && !pendingHides.contains(pid),
                  "pid \(pid) stands in as frontmost but is hidden")
        }

        return bad
    }

    func leafOrderForTests() -> [(String, [UInt32])] {
        workspaces.map { ($0.name, allLeaves(of: $0.root).compactMap(\.windowID)) }
    }

    /// One line for each workspace: `*` marks the current one and each focused
    /// window, and `+` a workspace on another display.
    private func describeWorkspaces() -> [String] {
        workspaces.map { ws in
            let marker = ws === current ? "*" : isVisible(ws) ? "+" : " "
            let focused = ws.focusedWindow
            var line = "\(marker)ws \(ws.name): \(describeTree(ws.root, focused: focused))"
            if !ws.floating.isEmpty {
                let floats = ws.floating.map { ($0 === focused ? "*" : "") + describe($0) }
                line += " floating{\(floats.joined(separator: " "))}"
            }
            if let f = ws.fullscreen { line += " fullscreen=\(describe(f))" }
            return line
        }
    }

    /// The workspaces, and the hide and focus records.
    func debugSnapshot() -> String {
        var lines = describeWorkspaces()
        lines.append("  hiddenApps=\(hiddenApps.sorted()) pendingHides=\(pendingHides.sorted())"
                     + " refusedHide=\(refusedHide.sorted()) hideResistant=\(hideResistant.sorted())"
                     + " heldHides=\(heldHides.keys.sorted()) temporarilyParked=\(temporarilyParked.count)"
                     + " expectedFallout=\(expectedFallout.sorted()) standIn=\(standIn.map(String.init) ?? "-")"
                     + " awaitingArrival=\(awaitingArrival) appearing=\(appearing.sorted())"
                     + " appSwitch=\(appSwitch.map { "from \($0.from.map(String.init) ?? "-")" } ?? "-")")
        lines.append("  hiddenWindows=\(hiddenWindows.compactMap { nodes[$0]?.displayTitle }.sorted())")
        return lines.joined(separator: "\n")
    }

    private func dumpState() {
        guard debugEnabled else { return }
        for line in describeWorkspaces() { debugLog(line) }
        if !hiddenApps.isEmpty {
            debugLog(" hidden apps: \(hiddenApps.sorted().map(String.init).joined(separator: ", "))")
        }
        if let pid = standIn { debugLog(" stand-in: pid \(pid)") }
        if !hiddenWindows.isEmpty {
            let parked = hiddenWindows.compactMap { nodes[$0].map(describe) }
            debugLog(" parked/hidden windows: \(parked.joined(separator: " "))")
        }
    }

    private func describeTree(_ node: Node, focused: WindowNode?) -> String {
        switch node {
        case let w as WindowNode:
            return (w === focused ? "*" : "") + describe(w) + (w.minimized ? "(min)" : "") + (w.nativeFullscreenDisplay.map { "(macOS fullscreen on \($0))" } ?? "")
        case let c as ContainerNode:
            let inner = c.children.map { describeTree($0, focused: focused) }.joined(separator: " ")
            return "\(c.layout.rawValue)[\(inner)]"
        default:
            return "?"
        }
    }

    // MARK: - Reload / exit

    private func reloadConfig() {
        var parser = ConfigParser()
        let newConfig = parser.parseFile(at: configPath)
        for warning in parser.warnings { log(warning) }
        config = newConfig
        hotkeys.bindings = config.bindings
        refreshScreensIfChanged()
        applyLayout()
        log("config reloaded")
    }

    private func shutdown() {
        prepareToExit()
        logSweepStatistics()
        log("exiting")
        exit(0)
    }

    func prepareToExit() {
        backend.stopSkippingBusyApps()
        backend.write(motions.compactMap { window, motion in step(window, motion, at: 1) })
        updateFrameClock()
        saveSessionIfChanged()
        restoreParkedWindows(where: isShown)
        for pid in hiddenApps { backend.unhideApp(pid: pid) }
        let screen = focusedOutput.frame
        var offset: CGFloat = 0
        for (window, node) in nodes where hiddenWindows.contains(window) && node.nativeFullscreenDisplay == nil {
            if let stashed = node.stashedFrame {
                backend.setFrame(window, stashed)
            } else {
                backend.setPosition(window, CGPoint(x: screen.minX + 40 + offset,
                                                    y: screen.minY + 40 + offset))
                offset = (offset + 30).truncatingRemainder(dividingBy: 240)
            }
        }
        titleBars.hideAll()
        Profiler.report()
    }
}
