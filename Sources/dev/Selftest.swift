import AppKit
@testable import ShojiCore

// MARK: - Headless self-test (`dev selftest`).
//
// Runs without Accessibility permission; attribute reads on the dummy AX
// elements fail.

private var failures = 0

let selfTestSubjects: [(name: String, test: () -> Void)] = [
    ("config", testConfig),
    ("key-tap", testKeyTap),
    ("tree", testTreeAndLayout),
    ("windows", testManagedWindows),
    ("wake", testWakeAndEviction),
    ("floating", testFloatingRulesAndRaises),
    ("displays", testDisplays),
    ("display-moves", testMovesBetweenDisplays),
    ("sweep", testSweepEviction),
    ("focus", testWorkspaceFocus),
    ("unhide-order", testUnhideOrder),
    ("refused-hide", testAppsThatRefuseToHide),
    ("finder", testFinderStandIn),
    ("app-switcher", testAppSwitcher),
    ("parking", testParkingUntilHidden),
    ("held-hides", testHeldHides),
    ("background-apps", testBackgroundApps),
    ("busy-apps", testBusyApps),
    ("window-states", testWindowStates),
    ("sessions", testSessions),
    ("resize", testResize),
    ("animation", testAnimation),
    ("fullscreen", testFullscreenAndEdges),
    ("macos-fullscreen", testMacOSFullscreen),
    ("config-blocks", testSkippedConfigBlocks),
    ("app", testApp),
    ("random-walks", testRandomWalks),
    ("live-backend", testLiveBackend),
]

/// Runs the named subjects, or all of them if `names` is empty.
func runSelfTest(_ names: [String]) -> Int32 {
    let unknown = names.filter { name in !selfTestSubjects.contains { $0.name == name } }
    guard unknown.isEmpty else {
        log("selftest: unknown subject \(unknown.joined(separator: ", ")) (try dev --help)")
        return 2
    }
    for subject in selfTestSubjects where names.isEmpty || names.contains(subject.name) {
        subject.test()
    }

    if failures == 0 {
        // With SHOJI_PROFILE=1, the times are shoji's own, since the simulator's
        // calls don't take time.
        Profiler.report()
        print("selftest OK")
        return 0
    }
    print("selftest: \(failures) failure(s)")
    return 1
}

private func expect(_ condition: Bool, _ message: String) {
    if !condition {
        failures += 1
        print("FAIL: \(message)")
    }
}

// Distinct pids give distinct AX elements.
private var nextPid: pid_t = 10_000

private func dummyWindow() -> AXWindow {
    nextPid += 1
    return AXWindow(element: AXUIElementCreateApplication(nextPid), pid: nextPid)
}

// The WindowManager against SimBackend, which emulates app quirks and
// counts frame writes, hides, raises and focus requests.
private let mainScreen = ScreenInfo(id: 1, name: "Main", frame: CGRect(x: 0, y: 25, width: 1440, height: 875),
                                    full: CGRect(x: 0, y: 0, width: 1440, height: 900))
private let sideScreen = ScreenInfo(id: 2, name: "Side", frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
                                    full: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
/// Above Main, with its center to the right of Main's.
private let aboveScreen = ScreenInfo(id: 3, name: "Above", frame: CGRect(x: -400, y: -1415, width: 2560, height: 1415),
                                     full: CGRect(x: -400, y: -1440, width: 2560, height: 1440))
/// A manager whose events and queued work wait for the returned pump.
private func pumpedManager(on sim: SimBackend, config: Config, screens: [ScreenInfo],
                           appliesDeferredHides: Bool = false) -> (WindowManager, () -> Int) {
    let wm = WindowManager(config: config, configPath: "/dev/null",
                           backend: profileEnabled ? TimedBackend(sim) : sim,
                           barsEnabled: false, screens: { screens })
    var queue: [() -> Void] = []
    wm.enqueue = { queue.append($0) }
    wm.isMouseDown = { false }
    sim.onSpaceChange = { [weak wm] in wm?.activeSpaceChanged() }
    // Delayed work runs on the pump with no delay, so endless retries hit
    // the pump's step cap.
    wm.scheduleAfter = { _, block in queue.append(block) }
    // Not the real file. A test that checks the stored names sets its own.
    var resistantStore = Set<String>()
    wm.loadResistantNames = { resistantStore }
    wm.saveResistantNames = { resistantStore = $0 }
    // Delivers window events and runs queued work until neither is left.
    // Returns the step count; a count at the cap means a feedback loop.
    let pump: () -> Int = {
        var steps = 0
        while steps < 25 {
            if appliesDeferredHides, steps > 0 { sim.settleRequests(includingDeferredHides: true) }
            let events = sim.takePendingEvents()
            let blocks = queue
            queue.removeAll()
            if events.isEmpty && blocks.isEmpty {
                guard sim.hasUndeferredRequests else { break }
                sim.settleRequests()
                steps += 1
                continue
            }
            for event in events { wm.handleAX(event) }
            for block in blocks { block() }
            // shoji's requests take effect after the events queued before them.
            sim.settleRequests()
            steps += 1
        }
        return steps
    }
    return (wm, pump)
}

/// False while a test stages a focus request that the OS never completes.
private var heldHidesMustSettle = true

private func makeSim(screens: [ScreenInfo]? = nil, on existing: SimBackend? = nil,
                     _ configure: (inout Config) -> Void = { _ in })
    -> (SimBackend, WindowManager, () -> Int) {
    let sim = existing ?? SimBackend()
    var cfg = Config()
    cfg.titleHeight = 20
    configure(&cfg)
    let screens = screens ?? [mainScreen]
    sim.displays = screens.map(\.full)
    let (wm, run) = pumpedManager(on: sim, config: cfg, screens: screens)
    let pump: () -> Int = {
        let steps = run()
        for violation in wm.invariantViolations() {
            expect(false, "invariant: \(violation)")
        }
        expect(wm.heldHidePidsForTests.isEmpty || !heldHidesMustSettle,
               "shoji still holds the hide of pids \(wm.heldHidePidsForTests.sorted())")
        expect(!wm.awaitingArrivalForTests, "shoji still waits for the focused app to be active")
        return steps
    }
    return (sim, wm, pump)
}

/// Completes shoji's requests and reports them before its delayed work runs, as
/// macOS does. The pump runs the delayed work first.
private func deliverActivation(_ sim: SimBackend, _ wm: WindowManager) {
    sim.settleRequests()
    for event in sim.takePendingEvents() { wm.handleAX(event) }
}

/// The windows of the workspace's active tabs that a window in an inactive tab
/// covers on the simulated screen, as "back covers front". It skips a
/// workspace with a fullscreen window, which a focused window can cover, and one
/// with a macOS fullscreen window, which is on another Space.
private func coveredTabs(_ sim: SimBackend, _ workspace: Workspace) -> [String] {
    func active(_ node: Node) -> [WindowNode] {
        guard let container = node as? ContainerNode else { return allLeaves(of: node) }
        let children = container.layout.isSplit ? container.children : [container.focusedChild].compactMap { $0 }
        return children.flatMap(active)
    }
    guard workspace.fullscreen == nil,
          !workspace.allWindows.contains(where: { $0.nativeFullscreenDisplay != nil }) else { return [] }
    let shown = active(workspace.root).filter { !$0.minimized }
    let behind = allLeaves(of: workspace.root).filter { leaf in
        !leaf.minimized && !shown.contains { $0 === leaf }
    }
    return shown.flatMap { front in
        behind.compactMap { back in
            guard let f = sim.windows[front.window], let b = sim.windows[back.window],
                  f.frame.insetBy(dx: 1, dy: 1).intersects(b.frame),
                  let fi = sim.stack.firstIndex(of: front.window), let bi = sim.stack.firstIndex(of: back.window),
                  bi < fi else { return nil }
            return "\(b.title) covers \(f.title)"
        }
    }
}

private func inside(_ frame: CGRect, _ output: CGRect) -> Bool {
    output.insetBy(dx: -1, dy: -1).contains(frame)
}

/// A second manager on the same simulator, after it restores `session`.
private func nextRun(_ sim: SimBackend, _ session: SessionState, screens: [ScreenInfo]? = nil)
    -> (WindowManager, Int, () -> Int) {
    let (_, wm, pump) = makeSim(screens: screens, on: sim)
    let pids = Set(sim.windows.keys.map(\.pid)).sorted()
    let count = wm.restore(session, pids: pids)
    for pid in pids { wm.adoptWindows(of: pid) }
    _ = pump()
    return (wm, count, pump)
}

private func testConfig() {
    var parser = ConfigParser()
    let config = parser.parse(contents: """
    set $mod Mod4
    set $term open -a Terminal
    font pango:Menlo 13
    title_height 20
    gaps inner 6
    gaps outer 4
    client.focused #112233 #445566 #778899
    workspace_auto_back_and_forth yes
    bindsym $mod+Return exec $term
    bindsym $mod+Shift+2 move container to workspace number 2
    bindsym $mod+e layout toggle split
    bindsym $mod+grave workspace back_and_forth
    bogus_directive hello
    """)
    expect(config.bindings.count == 4, "expected 4 bindings, got \(config.bindings.count)")
    expect(config.gapsInner == 6 && config.gapsOuter == 4, "gaps parsed")
    expect(config.titleHeight == 20, "title_height parsed")
    expect(config.fontSize == 13, "font size parsed")
    expect(config.workspaceAutoBackAndForth, "workspace_auto_back_and_forth parsed")
    expect(parser.warnings.count == 1 && parser.warnings[0].contains("bogus_directive"),
           "exactly the bogus directive warns: \(parser.warnings)")
    let combo = try? parseKeyCombo("Mod4+Shift+2")
    expect(combo != nil && config.bindings[combo!] != nil, "mod+shift+2 bound")
    if let cmd = config.bindings[combo!], case .moveToWorkspace(.named("2")) = cmd {} else {
        expect(false, "mod+shift+2 is move-to-workspace 2")
    }
}

private func testKeyTap() {
    // The cmd-tab switcher, from the key tap's events. A real cmd-tab is Tab
    // key-downs with cmd held, then a flagsChanged when cmd is released.
    do {
        let tab = keyCodeTable["tab"]!, escape = keyCodeTable["escape"]!
        let period = keyCodeTable["period"]!, letterA = keyCodeTable["a"]!
        let commandKey = 55
        func makeTap() -> (HotkeyManager, () -> [AppSwitcherPhase]) {
            let keys = HotkeyManager()
            var phases: [AppSwitcherPhase] = []
            keys.appSwitcherHandler = { phases.append($0) }
            keys.deliver = { $0() }
            return (keys, { phases })
        }
        /// True if the tap passes the key to the system.
        func press(_ keys: HotkeyManager, _ code: Int, _ flags: CGEventFlags) -> Bool {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)
            else { return true }
            event.flags = flags
            return keys.handle(type: .keyDown, event: event) != nil
        }
        func hold(_ keys: HotkeyManager, _ flags: CGEventFlags) {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(commandKey),
                                      keyDown: flags.contains(.maskCommand)) else { return }
            event.type = .flagsChanged
            event.flags = flags
            _ = keys.handle(type: .flagsChanged, event: event)
        }
        if CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(tab), keyDown: true) == nil {
            print("note: skipping the key tap checks (cannot build key events here)")
        } else {
            var (keys, phases) = makeTap()
            hold(keys, .maskCommand)
            expect(phases().isEmpty, "tap: cmd alone opens nothing")
            expect(press(keys, tab, .maskCommand), "tap: cmd-tab passes through to the Dock")
            expect(phases() == [.opened], "tap: cmd-tab opens the switcher, got \(phases())")
            _ = press(keys, tab, .maskCommand)
            _ = press(keys, tab, [.maskCommand, .maskShift])
            expect(phases() == [.opened], "tap: further tabs are the same switcher, got \(phases())")
            hold(keys, [])
            expect(phases() == [.opened, .committed], "tap: the release of cmd commits the switch, got \(phases())")
            hold(keys, .maskCommand)
            hold(keys, [])
            expect(phases() == [.opened, .committed], "tap: a later cmd press reports nothing, got \(phases())")

            (keys, phases) = makeTap()
            _ = press(keys, tab, [.maskCommand, .maskShift])
            _ = press(keys, escape, .maskCommand)
            hold(keys, [])
            expect(phases() == [.opened, .cancelled], "tap: Escape cancels the switcher, got \(phases())")
            _ = press(keys, tab, .maskCommand)
            _ = press(keys, period, .maskCommand)
            expect(phases() == [.opened, .cancelled, .opened, .cancelled],
                   "tap: cmd-period cancels the switcher, got \(phases())")

            (keys, phases) = makeTap()
            _ = press(keys, tab, [])
            _ = press(keys, tab, .maskAlternate)
            _ = press(keys, tab, [.maskCommand, .maskAlternate])
            _ = press(keys, tab, [.maskCommand, .maskControl])
            _ = press(keys, escape, .maskCommand)
            hold(keys, [])
            expect(phases().isEmpty, "tap: only cmd-tab and cmd-shift-tab open the switcher, got \(phases())")

            // The tap misses the release of cmd if the tap was off or secure
            // input was on.
            (keys, phases) = makeTap()
            _ = press(keys, tab, .maskCommand)
            _ = press(keys, letterA, [])
            expect(phases() == [.opened, .committed], "tap: a key without cmd closes a switcher left open, got \(phases())")
            _ = press(keys, tab, .maskCommand)
            _ = keys.handle(type: .tapDisabledByTimeout,
                            event: CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(tab), keyDown: true)!)
            expect(phases() == [.opened, .committed, .opened, .committed],
                   "tap: a disabled tap may have lost the release, so the switcher is closed, got \(phases())")

            (keys, phases) = makeTap()
            let combo = KeyCombo(keyCode: CGKeyCode(tab), modifiers: KeyCombo.normalize(.maskCommand))
            keys.bindings = [combo: .workspace(.next)]
            expect(!press(keys, tab, .maskCommand), "tap: a bound cmd-tab is consumed")
            hold(keys, [])
            expect(phases().isEmpty, "tap: a consumed cmd-tab doesn't open a switcher, got \(phases())")
            keys.suspended = true
            expect(press(keys, tab, .maskCommand), "tap: a suspended binding passes through")
            expect(phases() == [.opened], "tap: ...and then it does reach the Dock, got \(phases())")

            let left: CGEventFlags = [.maskAlternate, .leftAlternate]
            let right: CGEventFlags = [.maskAlternate, .rightAlternate]
            func tap(_ config: String) -> HotkeyManager {
                var parser = ConfigParser()
                let (keys, _) = makeTap()
                keys.bindings = parser.parse(contents: config).bindings
                expect(parser.warnings.isEmpty, "tap: the Option bindings parse, got \(parser.warnings)")
                return keys
            }
            keys = tap("set $mod LeftAlt\nbindsym $mod+a kill\nbindsym $mod+Shift+a reload")
            expect(!press(keys, letterA, left), "tap: LeftAlt+a is consumed with the left Option key")
            expect(!press(keys, letterA, left.union(.maskShift)), "tap: LeftAlt+Shift+a is consumed")
            expect(press(keys, letterA, right), "tap: right Option+a types a symbol if only LeftAlt+a is bound")
            expect(press(keys, letterA, right.union(.maskShift)), "tap: right Option+Shift+a types a symbol")
            expect(press(keys, letterA, left.union(right)), "tap: LeftAlt+a isn't both Option keys")
            expect(press(keys, letterA, []), "tap: LeftAlt+a isn't a plain a")

            keys = tap("bindsym RightOption+a kill")
            expect(!press(keys, letterA, right), "tap: RightOption+a is consumed with the right Option key")
            expect(press(keys, letterA, left), "tap: RightOption+a isn't the left Option key")

            keys = tap("bindsym Mod1+a kill")
            for flags in [left, right, left.union(right), .maskAlternate] {
                expect(!press(keys, letterA, flags), "tap: Mod1+a is consumed with any Option key, flags \(flags.rawValue)")
            }
        }
    }
}

private func testTreeAndLayout() {
    let ws = Workspace(name: "1", layout: .splitH)
    let a = WindowNode(window: dummyWindow())
    let b = WindowNode(window: dummyWindow())
    let c = WindowNode(window: dummyWindow())
    ws.root.insert(a)
    ws.root.insert(b)
    setFocusPath(to: b)
    expect(focusedLeaf(of: ws.root) === b, "focus path reaches b")

    // `split v` on b, then a new window in the new container.
    let sub = ContainerNode(layout: .splitV)
    let idx = ws.root.index(of: b)!
    ws.root.insert(sub, at: idx)
    sub.insert(b)
    ws.root.markFocused(sub)
    sub.insert(c, at: 1)
    setFocusPath(to: c)
    expect(ws.root.children.count == 2, "root has [a, sub]")
    expect(sub.children.count == 2 && sub.children[0] === b && sub.children[1] === c,
           "sub is [b, c]")
    expect(allLeaves(of: ws.root).count == 3, "three leaves")

    sub.remove(c)
    cleanupTree(startingAt: sub, root: ws.root)
    expect(b.parent === ws.root, "b hoisted back to root after dissolve")
    expect(ws.root.children.count == 2, "root back to [a, b]")
    expect(focusedLeaf(of: ws.root) === b,
           "dissolve keeps the focus path on the hoisted child, not a sibling")

    // `move left` of the last window in a nested split doesn't leave an empty container.
    do {
        let tabs = Workspace(name: "t", layout: .tabbed)
        let x = WindowNode(window: dummyWindow())
        let y = WindowNode(window: dummyWindow())
        tabs.root.insert(x)
        let nested = ContainerNode(layout: .splitV)
        tabs.root.insert(nested)
        nested.insert(y)
        setFocusPath(to: y)
        tabs.root.insert(y, at: 1)
        cleanupTree(startingAt: nested, root: tabs.root)
        expect(nested.parent == nil, "empty split container removed from tree")
        expect(tabs.root.children.count == 2 && tabs.root.children.allSatisfy { $0 is WindowNode },
               "root is two plain windows, no husk container")
    }

    var cfg = Config()
    cfg.titleHeight = 20
    cfg.gapsInner = 0
    cfg.gapsOuter = 0
    let screen = CGRect(x: 0, y: 25, width: 1000, height: 575)
    setFocusPath(to: b)
    var engine = LayoutEngine(config: cfg, globalFocus: b)
    var result = engine.compute(workspace: ws, screen: screen)
    expect(result.bars.isEmpty, "default_border pixel: no bars in split mode")
    expect(result.frames.count == 2 && result.frames[0].1.minY == 25 && result.frames[0].1.height == 575,
           "split windows fill their tiles when bars are off")

    cfg.drawLeafTitleBars = true
    engine = LayoutEngine(config: cfg, globalFocus: b)
    result = engine.compute(workspace: ws, screen: screen)
    expect(result.frames.count == 2, "two visible frames")
    expect(result.bars.count == 2, "one bar per window")
    if result.frames.count == 2 {
        let fa = result.frames[0].1, fb = result.frames[1].1
        expect(fa.width == 500 && fb.width == 500, "equal split widths, got \(fa.width)/\(fb.width)")
        expect(fa.minY == 45 && fa.height == 555, "bar strip reserved above window")
        expect(fb.minX == 500, "second window starts at midpoint")
    }
    let focusedStates = result.bars.flatMap(\.items).filter { $0.state == .focused }
    expect(focusedStates.count == 1 && focusedStates[0].title == b.displayTitle,
           "exactly the focused window's bar is focused-colored")

    ws.root.layout = .tabbed
    engine = LayoutEngine(config: cfg, globalFocus: b)
    result = engine.compute(workspace: ws, screen: screen)
    expect(result.frames.count == 2, "tabbed: both tabs keep frames")
    expect(result.raised.contains(b.window), "tabbed: active tab raised above siblings")
    expect(result.bars.count == 1 && result.bars[0].items.count == 2, "tabbed: one bar, two tabs")
    let content = CGRect(x: 0, y: 45, width: 1000, height: 555)
    expect(result.frames.allSatisfy { $0.1 == content },
           "all tabs share the content rect, got \(result.frames.map(\.1))")

    ws.fullscreen = b
    engine = LayoutEngine(config: cfg, globalFocus: b)
    result = engine.compute(workspace: ws, screen: screen)
    expect(result.frames.count == 2, "fullscreen: siblings keep their frames")
    expect(result.frames.first { $0.0 == b.window }?.1 == screen, "fullscreen covers screen")
    expect(result.frames.first { $0.0 == a.window }?.1 == content,
           "fullscreen: the sibling keeps its tile, it is not parked")
    expect(result.bars.isEmpty, "fullscreen: no bars")
    expect(result.raised == [b.window], "fullscreen: nothing is raised above it")
    ws.fullscreen = nil

    b.customTitle = "renamed"
    expect(b.displayTitle == "renamed", "custom title wins")
    b.customTitle = nil
    expect(b.displayTitle == "(untitled)", "dummy window falls back to (untitled)")

    let names = [Workspace(name: "9", layout: .splitH),
                 Workspace(name: "10", layout: .splitH),
                 Workspace(name: "mail", layout: .splitH),
                 Workspace(name: "2", layout: .splitH)]
        .sorted { $0.sortKey < $1.sortKey }.map(\.name)
    expect(names == ["2", "9", "10", "mail"], "workspace sort order, got \(names)")
}

private func testManagedWindows() {
    // The terminal rounds its height to a cell grid, so it never takes shoji's exact frame.
    do {
        let (sim, wm, pump) = makeSim()
        let term = sim.addWindow(title: "zsh", appName: "Ghostty",
                                 frame: CGRect(x: 0, y: 40, width: 600, height: 500), heightGrid: 18)
        let browser = sim.addWindow(title: "docs", appName: "Firefox",
                                    frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        let editor = sim.addWindow(title: "main.swift", appName: "Zed",
                                   frame: CGRect(x: 300, y: 40, width: 600, height: 500))
        for w in [term, browser, editor] { wm.manage(window: w, focusIt: true) }
        expect(pump() < 25, "initial adoption reaches quiescence")

        sim.resetCounters()
        for _ in 0..<6 {
            wm.handle(.layout(.toggleSplit))
            expect(pump() < 25, "layout toggle reaches quiescence (no setFrame fight loop)")
        }
        expect(sim.setFrameCalls <= 6 * 3,
               "6 toggles cost at most one setFrame per window each, got \(sim.setFrameCalls)")

        sim.resetCounters()
        for _ in 0..<4 {
            wm.handle(.focus(.right))
            _ = pump()
        }
        expect(sim.setFrameCalls == 0 && sim.setPositionCalls == 0,
               "focus navigation costs zero frame traffic, got \(sim.setFrameCalls)/\(sim.setPositionCalls)")

        let homes = [term, browser, editor].map { sim.windows[$0]!.frame }
        sim.resetCounters()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(sim.hideAppCalls == 3, "leaving parks whole apps via hide, got \(sim.hideAppCalls)")
        expect([term, browser, editor].map { sim.windows[$0]!.frame } == homes,
               "each window of a hidden app is in its position")
        expect(sim.visibleMoves == sim.visibleExits && sim.visibleExits == 3,
               "leaving takes each window off screen and doesn't move a window into view, got \(sim.visibleMoves) move(s), \(sim.visibleExits) exit(s)")
        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        _ = pump()
        expect(sim.setFrameCalls == 0 && sim.setPositionCalls == 0,
               "returning to a workspace moves nothing (windows reappear in place)")
        expect(sim.visibleMoves == 0,
               "returning causes zero visible motion, got \(sim.visibleMoves)")
        expect(wm.currentWorkspace.name == "1", "round trip ends on workspace 1")

        wm.handle(.layout(.tabbed))
        _ = pump()
        sim.resetCounters()
        wm.handle(.focus(.right))
        _ = pump()
        expect(sim.setFrameCalls == 0 && sim.setPositionCalls == 0,
               "tab switch moves nothing, got \(sim.setFrameCalls)/\(sim.setPositionCalls)")
    }

    // shoji rebinds a window that gets a new AX element (Chromium does this)
    // without moving it in the tree.
    do {
        let (sim, wm, pump) = makeSim()
        let left = sim.addWindow(title: "left", appName: "A",
                                 frame: CGRect(x: 0, y: 40, width: 400, height: 500))
        let mid = sim.addWindow(title: "mid", appName: "B",
                                frame: CGRect(x: 400, y: 40, width: 400, height: 500))
        let right = sim.addWindow(title: "right", appName: "C",
                                  frame: CGRect(x: 800, y: 40, width: 400, height: 500))
        for w in [left, mid, right] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        let before = allLeaves(of: wm.currentWorkspace.root).map(\.lastKnownTitle)
        _ = sim.churnElement(left)
        _ = pump()
        let after = allLeaves(of: wm.currentWorkspace.root).map(\.lastKnownTitle)
        expect(after == before,
               "element churn preserves tree order, got \(after) vs \(before)")
    }

    // Chromium swaps the AX element of a window on a workspace that isn't shown.
    do {
        let (sim, wm, pump) = makeSim()
        let chrome = sim.addWindow(title: "chrome", appName: "Chrome",
                                   frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: chrome, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        let term = sim.addWindow(title: "term", appName: "Ghostty",
                                 frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: term, focusIt: true)
        _ = pump()
        wm.now = { Date().addingTimeInterval(10) }
        _ = sim.churnElement(chrome)
        _ = pump()
        expect(wm.currentWorkspace.name == "2",
               "background churn must not switch workspaces, got \(wm.currentWorkspace.name)")
        expect(wm.currentWorkspace.focusedWindow?.window == term,
               "background churn must not steal focus")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        for w in [a, b] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        sim.vanish(a)
        wm.handle(.focus(.left))
        _ = pump()
        expect(allLeaves(of: wm.currentWorkspace.root).count == 1,
               "focusing a vanished window evicts it")
        expect(wm.currentWorkspace.focusedWindow?.window == b,
               "focus goes to a live window, not a zombie")
        let c = sim.addWindow(title: "c", appName: "C",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: c, focusIt: false)
        _ = pump()
        sim.vanish(c)
        wm.sweep(); _ = pump()
        expect(allLeaves(of: wm.currentWorkspace.root).count == 1,
               "sweep evicts OS-dead windows on the first pass")
    }

    // Chrome creates invisible helper windows that post AXWindowCreated but
    // never get focus.
    do {
        let (sim, wm, pump) = makeSim()
        let term = sim.addWindow(title: "term", appName: "Ghostty",
                                 frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let chrome = sim.addWindow(title: "chrome", appName: "Chrome",
                                   frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        wm.manage(window: term, focusIt: true)
        wm.manage(window: chrome, focusIt: true)
        _ = pump()
        let phantom = sim.addWindow(title: "", appName: "Chrome",
                                    frame: CGRect(x: 0, y: 0, width: 100, height: 100),
                                    ownPid: chrome.pid, resizable: false)
        wm.handleAX(.windowCreated(phantom))
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == chrome,
               "an unfocused helper window must not steal focus")
        expect(wm.currentWorkspace.floating.count == 1,
               "the helper window is still adopted, as floating")
        sim.userActivates(phantom)
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == phantom,
               "OS focus on a floating window is recorded")
        wm.handle(.focus(.left))
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == chrome,
               "directional focus escapes floating back into the tiled tree")
    }

    // Chrome's extensions menu is a real AXWindow, which kAXWindowsAttribute
    // lists and the app reports as its focused window.
    do {
        let (sim, wm, pump) = makeSim()
        let browser = sim.addWindow(title: "page", appName: "Chrome",
                                    frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: browser, focusIt: true)
        _ = pump()
        sim.resetCounters()

        let bubble = sim.addWindow(title: "", appName: "Chrome",
                                   frame: CGRect(x: 1054, y: 141, width: 320, height: 301),
                                   ownPid: browser.pid, resizable: false, popup: true)
        wm.handleAX(.windowCreated(bubble))
        _ = pump()
        expect(wm.currentWorkspace.floating.isEmpty,
               "a transient popup is never adopted as floating")
        expect(allLeaves(of: wm.currentWorkspace.root).count == 1,
               "a transient popup is never tiled")
        expect(wm.currentWorkspace.focusedWindow?.window == browser,
               "the focus record stays on the browser window")
        expect(sim.focusCalls == 0,
               "shoji never writes focus attributes to a popup; that write closes it")

        // Chrome also posts a focus event for the menu.
        wm.handleAX(.focusChanged(browser.pid))
        _ = pump()
        expect(wm.currentWorkspace.floating.isEmpty,
               "the focus-change path does not adopt a popup either")
        expect(wm.currentWorkspace.focusedWindow?.window == browser,
               "a popup's focus event leaves the focus record alone")
        expect(sim.focusCalls == 0,
               "no focus write reaches the popup via the focus-change path")

        wm.sweep()
        _ = pump()
        expect(wm.currentWorkspace.floating.isEmpty, "the sweep does not adopt a popup")
        expect(sim.focusCalls == 0, "the sweep doesn't send a focus write to the popup")
    }

    // A busy app posts a burst of focus events while its AX reads time out.
    do {
        let (sim, wm, pump) = makeSim()
        let w = sim.addWindow(title: "busy", appName: "Busy",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: w, focusIt: true)
        _ = pump()
        sim.unresponsivePids.insert(w.pid)
        sim.resetCounters()
        for _ in 0..<12 { wm.handleAX(.focusChanged(w.pid)) }
        expect(pump() < 25, "a focus-event burst reaches quiescence")
        // One chain is the first read and three retries.
        expect(sim.focusedWindowCalls <= 4,
               "a burst of focus events costs one retry chain (<=4 reads), got \(sim.focusedWindowCalls)")
        sim.unresponsivePids.remove(w.pid)
        sim.resetCounters()
        wm.handleAX(.focusChanged(w.pid))
        _ = pump()
        expect(sim.focusedWindowCalls >= 1, "focus events resume after the app recovers")
    }

    // shoji drops a focus event from an app whose hide is pending, however
    // late it arrives, and follows a user activation.
    do {
        let (sim, wm, pump) = makeSim()
        sim.asyncHides = true
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: b, focusIt: true)
        _ = pump()
        expect(wm.currentWorkspace.name == "2", "on workspace 2")

        // A's hide hasn't taken effect, so A still posts focus events.
        wm.now = { Date().addingTimeInterval(3600) }
        wm.handleAX(.focusChanged(a.pid))
        _ = pump()
        expect(wm.currentWorkspace.name == "2",
               "late fallout from an in-flight hide never switches workspaces")

        sim.settleRequests(includingDeferredHides: true)
        wm.sweep(); _ = pump()
        expect(wm.currentWorkspace.name == "2", "a hidden app cannot steal the workspace")

        sim.unhideApp(pid: a.pid)
        sim.userActivates(a)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "a real user activation still follows focus across workspaces")
    }
}

private func testWakeAndEviction() {
    // shoji ignores focus events for a settle period after a wake, then
    // reconciles.
    do {
        let (sim, wm, pump) = makeSim()
        var t = Date()
        wm.now = { t }
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: b, focusIt: true)
        _ = pump()

        wm.systemDidWake("test wake")
        // On wake, macOS unhides A and replays its focus events.
        sim.unhideApp(pid: a.pid)
        t = t.addingTimeInterval(0.5)
        for _ in 0..<5 { wm.handleAX(.focusChanged(a.pid)) }
        expect(wm.currentWorkspace.name == "2", "the wake storm is ignored")

        t = t.addingTimeInterval(wm.wakeSettleDurationForTests + 0.2)
        _ = pump()
        expect(wm.currentWorkspace.name == "2", "reconcile stays on the live workspace")
        expect(sim.isAppHidden(pid: a.pid),
               "reconcile re-hides the app macOS unhid behind our back")
        expect(!sim.isAppHidden(pid: b.pid), "the visible workspace's app stays visible")
        expect(wm.currentWorkspace.focusedWindow?.window == b, "focus is re-asserted")
    }

    // Wake and unlock are separate notifications seconds apart. The unlock
    // extends the settle period, and the wake's timer must not end it.
    do {
        let (sim, wm, pump) = makeSim()
        var t = Date()
        wm.now = { t }
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: b, focusIt: true)
        _ = pump()

        wm.systemDidWake("test wake")
        t = t.addingTimeInterval(1.5)
        wm.systemDidWake("test unlock")
        // Past the wake's deadline but not the unlock's.
        t = t.addingTimeInterval(1.0)
        _ = pump()
        sim.unhideApp(pid: a.pid)
        wm.handleAX(.focusChanged(a.pid))
        expect(wm.currentWorkspace.name == "2",
               "storm tail inside the unlock's extension is still ignored")

        t = t.addingTimeInterval(1.2)
        _ = pump()
        expect(wm.currentWorkspace.name == "2", "the one reconcile runs after the LAST deadline")
        expect(sim.isAppHidden(pid: a.pid), "and re-hides what the storm unhid")
    }

    // The sweep can run before the wake notification arrives, while waking
    // apps list no live windows.
    do {
        let (sim, wm, pump) = makeSim()
        var t = Date()
        wm.now = { t }
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true)
        wm.manage(window: b, focusIt: false)
        _ = pump()

        sim.setValid(false, for: a)
        wm.sweep(); _ = pump()
        expect(allLeaves(of: wm.currentWorkspace.root).count == 2,
               "wake edge: the pre-notification sweep evicts nothing")

        // The reconcile resets the strike counts, so the dead read before the
        // wake doesn't count toward eviction.
        wm.systemDidWake("test wake")
        t = t.addingTimeInterval(wm.wakeSettleDurationForTests + 0.2)
        _ = pump()
        wm.sweep(); _ = pump()
        sim.setValid(true, for: a)
        wm.sweep(); _ = pump()
        expect(allLeaves(of: wm.currentWorkspace.root).count == 2,
               "wake edge: a slow-thawing app survives; reconcile reset the strikes")

        sim.vanish(b)
        wm.systemDidWake("test wake 2")
        t = t.addingTimeInterval(wm.wakeSettleDurationForTests + 0.2)
        _ = pump()
        expect(allLeaves(of: wm.currentWorkspace.root).count == 1,
               "wake edge: the reconcile sweeps immediately")
        expect(wm.wakeRepairsForTests["dead window removed"] == 1
                   && wm.sweepRepairsForTests["dead window removed"] == nil,
               "wake edge: the dead window is in the tally of the sweeps after wake,"
               + " got wake \(wm.wakeRepairsForTests), periodic \(wm.sweepRepairsForTests)")
    }

    // A tiled window (b) and a floating one (d) on ws 2 are unmanaged, then
    // shoji re-adopts them while the user is on ws 1.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2")))
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let c = sim.addWindow(title: "c", appName: "C",
                              frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        let d = sim.addWindow(title: "d", appName: "D",
                              frame: CGRect(x: 100, y: 100, width: 300, height: 200),
                              resizable: false)
        wm.manage(window: b, focusIt: true)
        wm.manage(window: c, focusIt: true)
        wm.manage(window: d, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()

        // While the OS window is alive, eviction takes three dead reads.
        sim.setValid(false, for: b)
        sim.setValid(false, for: d)
        wm.sweep(); _ = pump()
        expect(wm.leafOrderForTests().first { $0.0 == "2" }?.1
                   == [sim.windows[b]!.id, sim.windows[c]!.id],
               "staged: one dead read with a live OS window evicts nothing")
        wm.sweep(); wm.sweep(); _ = pump()
        expect(wm.leafOrderForTests().first { $0.0 == "2" }?.1 == [sim.windows[c]!.id],
               "staged: b evicted from ws 2")

        sim.setValid(true, for: b)
        sim.setValid(true, for: d)
        // `windowCreated` sets focusIt if the window is its app's focused
        // window, which is true in a background app too.
        wm.handleAX(.windowCreated(b))
        wm.adoptWindows(of: d.pid)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "restoring an evicted window never moves the user")
        expect(wm.leafOrderForTests().first { $0.0 == "2" }?.1
                   == [sim.windows[b]!.id, sim.windows[c]!.id],
               "b returns to ws 2 in its old tab slot, not to the current workspace")
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(wm.currentWorkspace.floating.first?.lastKnownTitle == "d",
               "the floating window returns to ws 2 as floating")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        sim.unresponsivePids.insert(a.pid)
        wm.handleAX(.windowDestroyed(a.element, a.pid))
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == a,
               "an unanswered window-list read never evicts")
        sim.unresponsivePids.remove(a.pid)
        wm.sweep(); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == a,
               "the window is still managed once the app answers again")
    }
}

private func testFloatingRulesAndRaises() {
    do {
        var parser = ConfigParser()
        let cfg = parser.parse(contents: """
        for_window [app="FaceTime"] floating enable
        for_window [title="Picture in Picture"] floating enable
        for_window [app="Google Chrome" title=Settings] floating enable
        """)
        expect(parser.warnings.isEmpty, "for_window parses cleanly: \(parser.warnings)")
        expect(cfg.floatingRules.count == 3, "three rules parsed, got \(cfg.floatingRules.count)")
        expect(cfg.floatingRules[0].matches(app: "FaceTime", title: "FaceTime"),
               "app rule matches FaceTime")
        expect(!cfg.floatingRules[0].matches(app: "Safari", title: "FaceTime docs"),
               "app rule is exact on app name, not title")
        expect(cfg.floatingRules[1].matches(app: "Firefox", title: "Picture in Picture"),
               "title rule matches any app")
        expect(cfg.floatingRules[2].matches(app: "Google Chrome", title: "Settings - Chrome"),
               "multi-word quoted app + title substring match")
        expect(!cfg.floatingRules[2].matches(app: "Google Chrome", title: "arb"),
               "all criteria in a rule must match")

        let (sim, wm, pump) = makeSim { $0.floatingRules = cfg.floatingRules }
        let facetime = sim.addWindow(title: "FaceTime", appName: "FaceTime",
                                     frame: CGRect(x: 100, y: 100, width: 640, height: 480))
        let editor = sim.addWindow(title: "main.swift", appName: "Zed",
                                   frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: facetime, focusIt: true)
        wm.manage(window: editor, focusIt: true)
        _ = pump()
        expect(wm.currentWorkspace.floating.count == 1
               && wm.currentWorkspace.floating.first?.window == facetime,
               "FaceTime floats by rule")
        expect(allLeaves(of: wm.currentWorkspace.root).count == 1,
               "non-matching window still tiles")
    }

    // Firefox implements AXRaise as makeKeyAndOrderFront, so a raise changes
    // its focused window.
    do {
        let (sim, wm, pump) = makeSim()
        let pid: pid_t = 500
        let a = sim.addWindow(title: "ff-a", appName: "Firefox",
                              frame: CGRect(x: 0, y: 40, width: 400, height: 500),
                              ownPid: pid, raiseFocuses: true)
        let b = sim.addWindow(title: "ff-b", appName: "Firefox",
                              frame: CGRect(x: 400, y: 40, width: 400, height: 500),
                              ownPid: pid, raiseFocuses: true)
        let c = sim.addWindow(title: "ff-c", appName: "Firefox",
                              frame: CGRect(x: 800, y: 40, width: 400, height: 500),
                              ownPid: pid, raiseFocuses: true)
        for w in [a, b, c] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        sim.resetCounters()
        wm.handle(.focus(.left))
        expect(pump() < 25, "same-app focus move reaches quiescence (no raise/focus storm)")
        expect(wm.currentWorkspace.focusedWindow?.window == b,
               "focus goes to the target and stays there, got \(wm.currentWorkspace.focusedWindow?.lastKnownTitle ?? "nil")")
        expect(sim.raiseCalls == 0,
               "focus within a split issues zero raises, got \(sim.raiseCalls)")
    }

    // A floating window, over tabs, from an app that focuses a window it
    // raises. Each tab switch raises the float again, and the app posts a
    // focused-window event although it isn't frontmost.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "zsh", appName: "Ghostty",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        let b = sim.addWindow(title: "docs", appName: "Firefox",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        let c = sim.addWindow(title: "main.swift", appName: "Zed",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        let chat = sim.addWindow(title: "Cher Hu", appName: "Messages",
                                 frame: CGRect(x: 300, y: 200, width: 400, height: 300),
                                 raiseFocuses: true)
        for w in [a, b, c] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        wm.handle(.layout(.tabbed))
        _ = pump()
        wm.manage(window: chat, focusIt: true)
        _ = pump()
        wm.handle(.floatingToggle)
        _ = pump()
        for _ in 0..<3 { wm.handle(.focus(.left)); _ = pump() }
        expect(wm.currentWorkspace.focusedWindow?.window == a,
               "raise-focus: starts on the first tab, got \(wm.currentWorkspace.focusedWindow?.lastKnownTitle ?? "nil")")
        wm.handle(.focus(.right))
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == b,
               "raise-focus: one keypress moves one tab, got \(wm.currentWorkspace.focusedWindow?.lastKnownTitle ?? "nil")")
        expect(sim.activePid == b.pid, "raise-focus: the tab's app is frontmost, got \(sim.activePid ?? 0)")
        wm.handle(.focus(.right))
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == c,
               "raise-focus: the second keypress moves the second tab, got \(wm.currentWorkspace.focusedWindow?.lastKnownTitle ?? "nil")")

        sim.userActivates(chat)
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == chat,
               "raise-focus: a click on the float is still focus")
    }

    // Xcode's settings window floats over its project window. Raising it before
    // the window that covers it makes it flash on screen.
    do {
        let (sim, wm, pump) = makeSim { $0.defaultLayout = .tabbed }
        let terminal = sim.addWindow(title: "terminal", appName: "Ghostty", frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        let project = sim.addWindow(title: "project", appName: "Xcode", frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        let settings = sim.addWindow(title: "settings", appName: "Xcode", frame: CGRect(x: 300, y: 200, width: 500, height: 400),
                                     ownPid: project.pid, resizable: false)
        for window in [terminal, project, settings] { wm.manage(window: window, focusIt: true); _ = pump() }
        expect(wm.currentWorkspace.floating.count == 1, "covered float: the settings window floats")
        expect(sim.stack.first == settings, "covered float: and is in front while it has focus")
        wm.handle(.focusModeToggle); _ = pump()
        sim.resetCounters()
        wm.handle(.focus(.left)); _ = pump()
        expect(!sim.raises.contains(settings) && sim.stack.first == terminal,
               "covered float: isn't raised when another tab covers it")
        sim.resetCounters()
        wm.handle(.focus(.right)); _ = pump()
        expect(!sim.raises.contains(settings) && sim.stack.first == project,
               "covered float: isn't raised when its own app's tab covers it")
    }

    // Only half of the float is over the focused window.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        let c = sim.addWindow(title: "c", appName: "C", frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        let float = sim.addWindow(title: "float", appName: "F", frame: CGRect(x: 520, y: 200, width: 400, height: 300),
                                  resizable: false)
        for window in [a, b] { wm.manage(window: window, focusIt: true); _ = pump() }
        wm.handle(.split(.vertical)); wm.handle(.layout(.tabbed)); _ = pump()
        for window in [c, float] { wm.manage(window: window, focusIt: true); _ = pump() }
        wm.handle(.focusModeToggle); wm.handle(.focus(.left)); _ = pump()
        expect(sim.stack.filter { [a, b, float].contains($0) } == [b, float, a],
               "half-covered float: is behind the focused tab and in front of the other window")
    }
}

private func testDisplays() {
    do {
        let (_, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        _ = pump()
        expect(wm.outputs.count == 2, "outputs: two displays, two outputs")
        expect(wm.visibleWorkspacesForTests.map(\.name) == ["1", "2"],
               "outputs: workspaces 1 and 2 start visible, got \(wm.visibleWorkspacesForTests.map(\.name))")
        expect(wm.focusedOutputForTests.name == "Main", "outputs: the first display is focused")
        expect(wm.parkPointForTests == CGPoint(x: 1440 + 1920 - 1, y: 1080 - 1),
               "outputs: parked windows go to the bottom-right display's corner, got \(wm.parkPointForTests)")
    }

    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        expect(inside(sim.windows[a]!.frame, mainScreen.frame), "focus output: a tiles on Main")
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Side" && wm.currentWorkspace.name == "2",
               "focus output right: Side is focused, showing ws 2")
        expect(!sim.windows[a]!.hidden, "focus output right: a stays on screen on Main")
        expect(sim.activePid == -1, "focus output right: an empty display hands focus to Finder")
        wm.handle(.focusOutput(.direction(.left))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Main" && sim.activePid == a.pid,
               "focus output left: back on Main with a focused")
        wm.handle(.focusOutput(.direction(.up))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Main", "focus output up: no display there, no-op")
        wm.handle(.focusOutput(.next)); _ = pump()
        expect(wm.focusedOutputForTests.name == "Side", "focus output next cycles")
        wm.handle(.focusOutput(.named("main"))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Main", "focus output by name")
    }

    // `move container to output` leaves focus behind, as i3 does.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        sim.resetCounters()
        wm.handle(.moveToOutput(.direction(.right))); _ = pump()
        expect(wm.currentWorkspace.name == "1" && wm.focusedOutputForTests.name == "Main",
               "move to output: focus stays on Main, got ws \(wm.currentWorkspace.name)")
        expect(wm.currentWorkspace.focusedWindow?.window == b, "move to output: b is focused at home")
        expect(!sim.windows[a]!.hidden && inside(sim.windows[a]!.frame, sideScreen.frame),
               "move to output: a is on screen inside Side, got \(sim.windows[a]!.frame)")
        expect(inside(sim.windows[b]!.frame, mainScreen.frame) && sim.windows[b]!.frame.width > 1000,
               "move to output: b takes the whole of Main")
        expect(sim.hideAppCalls == 0, "move to output: nothing was hidden, got \(sim.hideAppCalls) hide(s)")
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == a && sim.activePid == a.pid,
               "move to output: focusing Side focuses a")
    }

    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let x1 = sim.addWindow(title: "x1", appName: "X", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let x2 = sim.addWindow(title: "x2", appName: "X", frame: CGRect(x: 600, y: 40, width: 600, height: 500),
                               ownPid: x1.pid)
        wm.manage(window: x1, focusIt: true)
        wm.manage(window: x2, focusIt: true); _ = pump()
        wm.handle(.moveToOutput(.direction(.right))); _ = pump()
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        sim.resetCounters()
        wm.handle(.workspace(.named("3"))); _ = pump()
        expect(wm.currentWorkspace.name == "3" && wm.focusedOutputForTests.name == "Side",
               "spanning app: Side shows ws 3")
        expect(sim.hideAppCalls == 0,
               "spanning app: an app still on screen is never hidden, got \(sim.hideAppCalls) hide(s)")
        expect(!sim.windows[x1]!.hidden && inside(sim.windows[x1]!.frame, mainScreen.frame),
               "spanning app: x1 stays on screen on Main")
        expect(!sim.windows[x2]!.hidden && sim.windows[x2]!.frame.origin == wm.parkPointForTests,
               "spanning app: x2 is parked, not hidden (its app is on Main)")
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(inside(sim.windows[x2]!.frame, sideScreen.frame), "spanning app: x2 returns to its tile on Side")
    }

    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Side" && wm.currentWorkspace.name == "2",
               "workspace 2: focuses the display already showing it")
        expect(!sim.windows[a]!.hidden, "workspace 2: a stays on screen on Main")
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 1500, y: 40, width: 600, height: 500))
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("3"))); _ = pump()
        expect(wm.visibleWorkspacesForTests.map(\.name) == ["1", "3"],
               "workspace 3: opens on Side, got \(wm.visibleWorkspacesForTests.map(\.name))")
        expect(sim.windows[b]!.hidden && !sim.windows[a]!.hidden, "workspace 3: b hidden with ws 2, a untouched")
        wm.handle(.focusOutput(.direction(.left))); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Side" && wm.visibleWorkspacesForTests.map(\.name) == ["1", "2"],
               "workspace 2 from Main: shown on Side, focus follows, got \(wm.visibleWorkspacesForTests.map(\.name))")
        expect(!sim.windows[b]!.hidden && inside(sim.windows[b]!.frame, sideScreen.frame), "workspace 2: b is back")
        wm.handle(.workspace(.nextOnOutput)); _ = pump()
        expect(wm.currentWorkspace.name == "2", "next_on_output: Side has one workspace left, stays")
        wm.handle(.workspace(.next)); _ = pump()
        expect(wm.currentWorkspace.name == "1" && wm.focusedOutputForTests.name == "Main",
               "workspace next: cycles across displays, got \(wm.currentWorkspace.name)")
    }

    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 1500, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        expect(wm.focusedOutputForTests.name == "Main" && wm.currentWorkspace.focusedWindow?.window == a,
               "focus left at the edge crosses to Main")
        wm.handle(.focus(.up)); _ = pump()
        expect(wm.focusedOutputForTests.name == "Main", "focus up at the edge: no display above, stays")
        wm.handle(.move(.right)); _ = pump()
        expect(wm.visibleWorkspacesForTests[1].allWindows.count == 2 && wm.visibleWorkspacesForTests[0].isEmpty,
               "move right at the edge sends a to Side")
        expect(inside(sim.windows[a]!.frame, sideScreen.frame), "move right at the edge: a re-tiles on Side")
        expect(wm.focusedOutputForTests.name == "Side" && sim.activePid == a.pid,
               "move right at the edge: focus goes with a, got pid \(sim.activePid ?? 0)")
    }

    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 1500, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.focusOutput(.direction(.left))); _ = pump()
        wm.handle(.moveWorkspaceToOutput(.direction(.right))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Side" && wm.currentWorkspace.name == "1",
               "move workspace: ws 1 is on Side and focused, got \(wm.currentWorkspace.name) on \(wm.focusedOutputForTests.name)")
        expect(inside(sim.windows[a]!.frame, sideScreen.frame) && !sim.windows[a]!.hidden,
               "move workspace: a re-tiles on Side")
        expect(sim.windows[b]!.hidden, "move workspace: ws 2 left the screen, b hidden")
        expect(wm.visibleWorkspacesForTests[0].isEmpty, "move workspace: Main shows a fresh workspace")
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Side" && !sim.windows[b]!.hidden && sim.windows[a]!.hidden,
               "move workspace: ws 2 still belongs to Side")
    }

    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 1500, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.screens = { [mainScreen] }
        wm.screensChanged(); _ = pump()
        expect(wm.outputs.count == 1 && wm.focusedOutputForTests.name == "Main",
               "disconnect: one output left, focused")
        expect(sim.windows[b]!.hidden || sim.windows[b]!.frame.origin == wm.parkPointForTests,
               "disconnect: b left the screen")
        expect(!sim.windows[a]!.hidden && inside(sim.windows[a]!.frame, mainScreen.frame), "disconnect: a stays")
        expect(wm.parkPointForTests == CGPoint(x: 1439, y: 899), "disconnect: the park corner moved back")
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(!sim.windows[b]!.hidden && inside(sim.windows[b]!.frame, mainScreen.frame),
               "disconnect: ws 2 now shows on Main, got \(sim.windows[b]!.frame)")
        wm.screens = { [mainScreen, sideScreen] }
        wm.screensChanged(); _ = pump()
        expect(wm.outputs.count == 2 && wm.visibleWorkspacesForTests.map(\.name) == ["2", "3"],
               "reconnect: Side gets a fresh workspace, got \(wm.visibleWorkspacesForTests.map(\.name))")
        expect(!sim.windows[b]!.hidden && inside(sim.windows[b]!.frame, mainScreen.frame),
               "reconnect: b stays where the user had it")
    }

    do {
        var parser = ConfigParser()
        let parsed = parser.parse(contents: """
        workspace 5 output "Side Display" Main
        workspace 6 output
        workspace 7 output Main
        workspace 7 output Side
        """)
        expect(parsed.workspaceOutputs.map(\.workspace) == ["5", "7"]
                && parsed.workspaceOutputs[0].outputs == ["Side Display", "Main"]
                && parsed.workspaceOutputs[1].outputs == ["Side"],
               "workspace output: parsed, the later line for 7 replaces the earlier, got \(parsed.workspaceOutputs)")
        expect(parser.warnings.count == 2, "workspace output: a line with no display and a repeat warn: \(parser.warnings)")
    }
    // At startup a display shows the first workspace assigned to it, and a
    // number assigned to another display is skipped.
    do {
        let (_, wm, _) = makeSim(screens: [mainScreen, sideScreen]) {
            $0.workspaceOutputs = [("5", ["side"]), ("1", ["Side"])]
        }
        expect(wm.visibleWorkspacesForTests.map(\.name) == ["2", "5"],
               "workspace output: startup shows 2 on Main and 5 on Side, got \(wm.visibleWorkspacesForTests.map(\.name))")
    }
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen]) {
            $0.workspaceOutputs = [("1", ["Main"]), ("2", ["Side"]), ("7", ["Side"]), ("8", ["Missing", "Main"])]
        }
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        expect(wm.visibleWorkspacesForTests.map(\.name) == ["1", "2"] && wm.focusedOutputForTests.name == "Main",
               "workspace output: startup shows 1 and 2, got \(wm.visibleWorkspacesForTests.map(\.name))")
        wm.handle(.workspace(.named("7"))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Side" && wm.currentWorkspace.name == "7"
                && wm.visibleWorkspacesForTests.map(\.name) == ["1", "7"],
               "workspace output: 7 opens on Side, got \(wm.visibleWorkspacesForTests.map(\.name))"
               + " focused \(wm.focusedOutputForTests.name)")
        wm.manage(window: a, focusIt: true); _ = pump()
        expect(inside(sim.windows[a]!.frame, sideScreen.frame), "workspace output: a window opened on 7 is on Side")
        wm.handle(.workspace(.named("8"))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Main" && wm.currentWorkspace.name == "8",
               "workspace output: 8 opens on Main, its first connected display")
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        wm.handle(.workspace(.named("9"))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Side" && wm.currentWorkspace.name == "9",
               "workspace output: 9 has no list and opens on the focused display")
    }
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen]) {
            $0.workspaceOutputs = [("5", ["Side"]), ("6", ["Side"])]
        }
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let c = sim.addWindow(title: "c", appName: "C", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("5"))); _ = pump()
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("6"))); _ = pump()
        wm.manage(window: c, focusIt: true); _ = pump()
        expect(wm.currentWorkspace.name == "6" && inside(sim.windows[c]!.frame, mainScreen.frame),
               "workspace output: with Side missing, 6 opens on Main")
        wm.screens = { [mainScreen, sideScreen] }
        wm.screensChanged(); _ = pump()
        expect(wm.visibleWorkspacesForTests.map(\.name) == ["1", "6"] && wm.currentWorkspace.name == "6"
                && wm.focusedOutputForTests.name == "Side",
               "workspace output: Side connects and takes 6 with the focus, got "
               + "\(wm.visibleWorkspacesForTests.map(\.name)) focused \(wm.focusedOutputForTests.name)")
        expect(!sim.windows[c]!.hidden && inside(sim.windows[c]!.frame, sideScreen.frame),
               "workspace output: c is on Side, got \(sim.windows[c]!.frame)")
        expect(!sim.windows[a]!.hidden && inside(sim.windows[a]!.frame, mainScreen.frame),
               "workspace output: Main shows 1 again, got \(sim.windows[a]!.frame)")
        expect(sim.windows[b]!.hidden, "workspace output: 5 moved to Side and isn't shown")
        expect(wm.currentWorkspace.focusedWindow?.window == c && sim.frontmostPid() == c.pid,
               "workspace output: c keeps the focus")
        wm.handle(.workspace(.named("5"))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Side" && !sim.windows[b]!.hidden
                && inside(sim.windows[b]!.frame, sideScreen.frame) && !sim.windows[a]!.hidden,
               "workspace output: 5 shows on Side, got \(sim.windows[b]!.frame)")
        wm.screens = { [mainScreen] }
        wm.screensChanged(); _ = pump()
        expect(wm.currentWorkspace.name == "1" && sim.windows[b]!.hidden,
               "workspace output: Side disconnects, got workspace \(wm.currentWorkspace.name)")
        wm.screens = { [mainScreen, sideScreen] }
        wm.screensChanged(); _ = pump()
        expect(wm.visibleWorkspacesForTests.map(\.name) == ["1", "5"] && wm.focusedOutputForTests.name == "Main",
               "workspace output: Side connects again and shows 5, focus stays on Main, got "
               + "\(wm.visibleWorkspacesForTests.map(\.name)) focused \(wm.focusedOutputForTests.name)")
        expect(!sim.windows[b]!.hidden && inside(sim.windows[b]!.frame, sideScreen.frame)
                && sim.windows[c]!.hidden && !sim.windows[a]!.hidden,
               "workspace output: b is back on Side, got \(sim.windows[b]!.frame)")
    }
    do {
        let (_, wm, pump) = makeSim(screens: [mainScreen]) { $0.workspaceOutputs = [("5", ["Side"])] }
        wm.screens = { [mainScreen, sideScreen] }
        wm.screensChanged(); _ = pump()
        expect(wm.visibleWorkspacesForTests.map(\.name) == ["1", "5"],
               "workspace output: Side connects and shows a new 5, got \(wm.visibleWorkspacesForTests.map(\.name))")
    }

    // After a wake, a display's geometry can change with no notification.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 1500, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        wm.manage(window: b, focusIt: true); _ = pump()
        let wider = ScreenInfo(id: 2, name: "Side", frame: CGRect(x: 1440, y: 0, width: 2560, height: 1440),
                               full: CGRect(x: 1440, y: 0, width: 2560, height: 1440))
        wm.screens = { [mainScreen, wider] }
        wm.sweep(); _ = pump()
        expect(wm.sweepRepairsForTests["displays re-read"] == 1,
               "silent geometry change: the sweep counts it, got \(wm.sweepRepairsForTests)")
        expect(sim.windows[b]!.frame.width > 2000 && inside(sim.windows[b]!.frame, wider.frame),
               "silent geometry change: b re-tiles to the new frame, got \(sim.windows[b]!.frame)")
        expect(wm.visibleWorkspacesForTests.map(\.name) == ["1", "2"],
               "silent geometry change: workspaces stay put, got \(wm.visibleWorkspacesForTests.map(\.name))")
    }

    // A bare executable (SMAPI's Stardew) only becomes a regular app after
    // its launch notification.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        let game = sim.addWindow(title: "Stardew Valley", appName: "Stardew Valley",
                                 frame: CGRect(x: 100, y: 100, width: 1280, height: 720))
        wm.sweep(); _ = pump()
        expect(!wm.currentWorkspace.allWindows.contains { $0.window == game },
               "late app: not adopted while it is not a regular app")
        wm.managedAppPids = { [a.pid, game.pid] }
        wm.sweep(); _ = pump()
        expect(wm.currentWorkspace.allWindows.contains { $0.window == game },
               "late app: the sweep adopts its window")
    }

    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 1500, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.focusOutput(.direction(.left))); _ = pump()
        sim.resetCounters()
        sim.userActivates(b); _ = pump()
        expect(wm.focusedOutputForTests.name == "Side" && wm.currentWorkspace.focusedWindow?.window == b,
               "click across displays: focus follows to Side")
        expect(sim.hideAppCalls == 0 && !sim.windows[a]!.hidden, "click across displays: nothing hidden")
        expect(wm.visibleWorkspacesForTests.map(\.name) == ["1", "2"], "click across displays: no switch")
    }
}

private func testMacOSFullscreen() {
    func start() -> (SimBackend, WindowManager, () -> Int, [AXWindow]) {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, aboveScreen])
        wm.handle(.focusOutput(.named("Main"))); _ = pump()
        let windows = ["terminal", "browser", "game"].map { title in
            let window = sim.addWindow(title: title, appName: title, frame: CGRect(x: 0, y: 40, width: 600, height: 500))
            wm.manage(window: window, focusIt: true)
            sim.userActivates(window)
            return window
        }
        _ = pump()
        wm.handle(.layout(.tabbed)); _ = pump()
        return (sim, wm, pump, windows)
    }
    func workspace(on name: String, _ wm: WindowManager) -> Workspace {
        wm.outputs.first { $0.name == name }!.visible
    }
    func titles(_ workspace: Workspace) -> [String] { workspace.allWindows.map(\.lastKnownTitle) }

    // A game opens in the tabs on Main and goes fullscreen on Above.
    do {
        let (sim, wm, pump, w) = start()
        let (terminal, game) = (w[0], w[2])
        sim.setNativeFullscreen(game, on: aboveScreen.full); _ = pump()
        expect(titles(workspace(on: "Main", wm)) == ["terminal", "browser"],
               "macOS fullscreen: the game leaves the tabs on Main, got \(titles(workspace(on: "Main", wm)))")
        expect(titles(workspace(on: "Above", wm)) == ["game"], "macOS fullscreen: the game is on Above")
        expect(wm.focusedOutputForTests.name == "Above" && wm.currentWorkspace.focusedWindow?.window == game,
               "macOS fullscreen: the game keeps the focus")

        // Workspace switches on Main leave it alone.
        sim.userActivates(terminal); _ = pump()
        wm.handle(.workspace(.named("5"))); _ = pump()
        expect(!sim.windows[game]!.hidden && sim.windows[terminal]!.hidden,
               "macOS fullscreen: a workspace switch on Main only hides Main's apps")
        wm.handle(.workspace(.named("1"))); _ = pump()
        wm.handle(.focusOutput(.named("Above"))); _ = pump()
        wm.handle(.move(.down)); wm.handle(.moveToOutput(.named("Main"))); wm.handle(.floatingToggle); _ = pump()
        expect(titles(workspace(on: "Above", wm)) == ["game"], "macOS fullscreen: a move to Main does nothing")
        wm.handle(.resize(.change(.width, grow: true, px: 10, ppt: 10))); wm.handle(.floatingToggle); _ = pump()
        wm.reconcileAfterWake(); _ = pump()
        expect(sim.nativeFullscreenWrites.isEmpty, "macOS fullscreen: shoji doesn't move or resize it, got \(sim.nativeFullscreenWrites.count) write(s)")

        sim.setNativeFullscreen(game, on: nil); _ = pump()
        expect(sim.windows[game]!.frame == aboveScreen.frame,
               "macOS fullscreen: the game gets a tile on Above afterwards, got \(sim.windows[game]!.frame)")
    }

    // The game isn't the focused window, or it's already in fullscreen when shoji
    // first sees it.
    do {
        let (sim, wm, pump, w) = start()
        sim.userActivates(w[0]); _ = pump()
        sim.setNativeFullscreen(w[2], on: aboveScreen.full); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == w[0] && wm.focusedOutputForTests.name == "Main",
               "macOS fullscreen: the terminal keeps the focus")
        let late = sim.addWindow(title: "late", appName: "late", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        sim.setNativeFullscreen(late, on: aboveScreen.full)
        wm.manage(window: late, focusIt: false); _ = pump()
        expect(titles(workspace(on: "Above", wm)).sorted() == ["game", "late"] && sim.nativeFullscreenWrites.isEmpty,
               "macOS fullscreen: a new window joins Above at once")
    }

    // On the display it was on, it keeps its tab, and the other tabs keep theirs.
    do {
        let (sim, wm, pump, w) = start()
        let tile = sim.windows[w[0]]!.frame
        sim.setNativeFullscreen(w[2], on: mainScreen.full); _ = pump()
        expect(titles(workspace(on: "Main", wm)) == ["terminal", "browser", "game"], "macOS fullscreen: the game keeps its tab")
        expect(sim.windows[w[0]]!.frame == tile && sim.nativeFullscreenWrites.isEmpty, "macOS fullscreen: the tiles stay")
        // The user swipes to the desktop: the bars show there.
        expect(wm.barCountForTests == 0, "macOS fullscreen: no bars over the game")
        sim.onOtherSpace = [w[2]]
        wm.activeSpaceChanged(); _ = pump()
        expect(wm.barCountForTests == 1, "macOS fullscreen: the desktop has its tab bar")
        // The user swipes back, and shoji hasn't got the game's activation yet.
        sim.userActivates(w[0]); _ = pump()
        sim.onOtherSpace = []
        sim.resetCounters()
        wm.activeSpaceChanged(); _ = pump()
        expect(sim.raises.isEmpty && wm.barCountForTests == 0, "macOS fullscreen: no raise pulls the user back to the desktop")
        // The app sets its old frame at the end of the animation, after shoji's.
        sim.setNativeFullscreen(w[2], on: nil); _ = pump()
        sim.setFrameByApp(w[2], CGRect(x: 0, y: 40, width: 600, height: 500)); _ = pump()
        expect(sim.windows[w[2]]!.frame == tile, "macOS fullscreen: the game gets its tile back, got \(sim.windows[w[2]]!.frame)")
        wm.sweep(); _ = pump()
        sim.setFrameByApp(w[2], CGRect(x: 0, y: 40, width: 600, height: 500)); _ = pump()
        expect(sim.windows[w[2]]!.frame == tile, "macOS fullscreen: a sweep during the animation doesn't end the correction")
        wm.sweep(); _ = pump()
        sim.setFrameByApp(w[2], CGRect(x: 0, y: 40, width: 600, height: 500)); _ = pump()
        expect(sim.windows[w[2]]!.frame != tile, "macOS fullscreen: later, shoji leaves the app's frame alone")
    }

    // The app doesn't answer during the change, or shoji misses its events.
    do {
        let (sim, wm, pump, w) = start()
        sim.unresponsivePids = [w[2].pid]
        sim.setNativeFullscreen(w[2], on: aboveScreen.full)
        // shoji misses a resize of the game.
        wm.handle(.layout(.splitH)); _ = pump()
        expect(sim.isBusy(pid: w[2].pid), "macOS fullscreen: staged; the game is busy")
        sim.unresponsivePids = []; _ = pump()
        expect(titles(workspace(on: "Above", wm)) == ["game"], "macOS fullscreen: a busy game joins Above when it answers")
        expect(sim.nativeFullscreenWrites.isEmpty, "macOS fullscreen: shoji drops the frame that a busy game missed")
        sim.setNativeFullscreen(w[2], on: nil); _ = sim.takePendingEvents()
        wm.sweep(); _ = pump()
        expect(sim.windows[w[2]]!.frame == aboveScreen.frame, "macOS fullscreen: the sweep sees that the game left it")
        expect(wm.sweepRepairsForTests["macOS fullscreen state corrected"] != nil, "macOS fullscreen: the sweep counts it")
    }

    // A second window of its app is on Above too, and the app's raises take the key
    // focus, as in Gecko.
    do {
        let (sim, wm, pump, _) = start()
        wm.handle(.focusOutput(.named("Above"))); _ = pump()
        let a = sim.addWindow(title: "a", appName: "web", frame: CGRect(x: 0, y: -900, width: 600, height: 500), raiseFocuses: true)
        wm.manage(window: a, focusIt: true); _ = pump()
        let b = sim.addWindow(title: "b", appName: "web", frame: CGRect(x: 0, y: -900, width: 600, height: 500), ownPid: a.pid,
                              raiseFocuses: true)
        wm.manage(window: b, focusIt: true)
        sim.userActivates(b); _ = pump()
        sim.setNativeFullscreen(b, on: aboveScreen.full); _ = pump()
        for command in [Command.move(.down), .moveToOutput(.named("Main")), .moveToWorkspace(.named("5"))] {
            wm.handle(command); _ = pump()
            expect(wm.currentWorkspace.focusedWindow?.window == b && titles(workspace(on: "Above", wm)) == ["a", "b"],
                   "macOS fullscreen: '\(command)' does nothing if the app has another window there")
        }
        expect(sim.focusedWindow(pid: b.pid) == b, "macOS fullscreen: b keeps the key focus")
        // b goes to Main, whose workspace leaves. Its app can't hide, because a is on Above.
        sim.setNativeFullscreen(b, on: nil); _ = pump()
        sim.setNativeFullscreen(b, on: mainScreen.full); _ = pump()
        expect(titles(workspace(on: "Main", wm)).contains("b") && sim.focusedWindow(pid: b.pid) == b,
               "macOS fullscreen: b joins Main with the key focus")
        wm.handle(.workspace(.named("5"))); _ = pump()
        expect(wm.currentWorkspace.name == "5" && wm.barCountForTests == 0, "macOS fullscreen: staged; b covers workspace 5")
        expect(titles(wm.currentWorkspace) == ["b"] && wm.currentWorkspace.focusedWindow?.window == b && sim.activePid == b.pid,
               "macOS fullscreen: b stays on screen, so it joins workspace 5 with the focus")
    }

    // Floating windows.
    do {
        let (sim, wm, pump, w) = start()
        let game = w[2]
        wm.handle(.floatingToggle); _ = pump()
        let float = sim.windows[game]!.frame
        sim.setNativeFullscreen(game, on: aboveScreen.full); _ = pump()
        sim.setNativeFullscreen(game, on: nil); _ = pump()
        expect(titles(workspace(on: "Above", wm)) == ["game"] && inside(sim.windows[game]!.frame, aboveScreen.frame),
               "macOS fullscreen: a floating game is on Above afterwards, got \(sim.windows[game]!.frame)")
        // shoji's fullscreen, then macOS's.
        let home = sim.windows[game]!.frame
        wm.handle(.fullscreenToggle); _ = pump()
        sim.setNativeFullscreen(game, on: aboveScreen.full); _ = pump()
        wm.handle(.fullscreenToggle); _ = pump()
        sim.setNativeFullscreen(game, on: nil); _ = pump()
        wm.handle(.fullscreenToggle); _ = pump()
        expect(sim.windows[game]!.frame == home && home.size == float.size,
               "macOS fullscreen: a floating game gets its frame back, got \(sim.windows[game]!.frame)")
        // Parked, then in fullscreen, across a restart of shoji.
        sim.setRefusesHide(true, for: game)
        wm.handle(.workspace(.named("5"))); _ = pump()
        expect(sim.windows[game]!.frame.origin == wm.parkPointForTests, "macOS fullscreen: staged; the game is parked")
        sim.onOtherSpace = [game]
        sim.setNativeFullscreen(game, on: aboveScreen.full); _ = pump()
        let (next, _, nextPump) = nextRun(sim, wm.sessionSnapshot(), screens: [mainScreen, aboveScreen])
        next.handle(.workspace(.named("1"))); _ = nextPump()
        sim.onOtherSpace = []
        sim.setNativeFullscreen(game, on: nil); _ = nextPump()
        expect(sim.windows[game]!.frame == home && next.currentWorkspace.focusedWindow?.window == game,
               "macOS fullscreen: a parked game gets its frame back, got \(sim.windows[game]!.frame)")
    }

    // Its workspace comes back on another display than the one it's on.
    do {
        let (sim, wm, pump, w) = start()
        wm.handle(.moveToWorkspace(.named("5"))); _ = pump()
        sim.setNativeFullscreen(w[2], on: aboveScreen.full); wm.sweep(); _ = pump()
        expect(!titles(workspace(on: "Above", wm)).contains("game"), "macOS fullscreen: a hidden window stays on its workspace")
        wm.handle(.workspace(.named("5"))); _ = pump()
        expect(titles(workspace(on: "Above", wm)) == ["game"] && sim.activePid == w[2].pid,
               "macOS fullscreen: the game joins Above when its workspace shows, with the focus")
    }
}

private func testMovesBetweenDisplays() {
    func add(_ sim: SimBackend, _ wm: WindowManager, _ title: String, ownPid: pid_t? = nil) -> AXWindow {
        let window = sim.addWindow(title: title, appName: title.uppercased(),
                                   frame: CGRect(x: 0, y: 40, width: 600, height: 500), ownPid: ownPid)
        wm.manage(window: window, focusIt: true)
        return window
    }

    // Until an app learns of the move, it cuts the size down to the old display's.
    let sizeCases: [(String, [Command], ScreenInfo)] = [
        ("move up", [.move(.up)], aboveScreen),
        ("move to output", [.moveToOutput(.direction(.up))], aboveScreen),
        ("move to workspace", [.moveToWorkspace(.named("1"))], aboveScreen),
        ("move workspace", [.moveWorkspaceToOutput(.direction(.up))], aboveScreen),
        ("move up and back", [.move(.up), .move(.down)], mainScreen),
    ]
    for (name, commands, destination) in sizeCases {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, aboveScreen])
        wm.handle(.focusOutput(.named("Main"))); _ = pump()
        let a = add(sim, wm, "a"); _ = pump()
        expect(sim.windows[a]!.frame == mainScreen.frame, "\(name): a fills Main, got \(sim.windows[a]!.frame)")
        for command in commands { wm.handle(command); _ = pump() }
        expect(sim.windows[a]!.frame == destination.frame,
               "\(name): a fills \(destination.name), got \(sim.windows[a]!.frame)")
        expect(wm.focusedOutputForTests.name == destination.name && sim.activePid == a.pid,
               "\(name): a keeps the focus, got pid \(sim.activePid ?? 0) on \(wm.focusedOutputForTests.name)")
    }

    // A terminal rounds its height, so its size is never the one shoji set.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, aboveScreen])
        wm.handle(.focusOutput(.named("Main"))); _ = pump()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500), heightGrid: 17)
        wm.manage(window: a, focusIt: true); _ = pump()
        sim.resetCounters()
        wm.handle(.move(.up)); _ = pump()
        expect(sim.windows[a]!.frame.width == aboveScreen.frame.width, "grid: a gets the full width")
        expect(sim.setFrameCalls <= 5, "grid: shoji stops setting the size, got \(sim.setFrameCalls) writes")
        sim.resetCounters()
        wm.handle(.layout(.tabbed)); wm.handle(.layout(.splitH)); _ = pump()
        expect(sim.setFrameCalls == 0, "grid: later layouts don't set it again, got \(sim.setFrameCalls)")
    }

    // The app is busy during the move and answers later.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, aboveScreen])
        wm.handle(.focusOutput(.named("Main"))); _ = pump()
        let a = add(sim, wm, "a"); _ = pump()
        sim.unresponsivePids = [a.pid]
        wm.handle(.move(.up)); _ = pump()
        sim.unresponsivePids = []; _ = pump()
        expect(sim.windows[a]!.frame == aboveScreen.frame, "busy: a fills Above, got \(sim.windows[a]!.frame)")
    }

    // Focus goes with a window that a direction moves to another display. The
    // other commands leave it behind, unless that leaves nothing to focus.
    for (name, command, follows) in [("move right", Command.move(.right), true),
                                     ("move to output", .moveToOutput(.direction(.right)), false),
                                     ("move to workspace", .moveToWorkspace(.named("2")), false)] {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = add(sim, wm, "a"), b = add(sim, wm, "b", ownPid: a.pid); _ = pump()
        sim.resetCounters()
        wm.handle(command); _ = pump()
        let focused = follows ? b : a
        expect(wm.currentWorkspace.focusedWindow?.window == focused && sim.focusedWindow(pid: a.pid) == focused,
               "\(name): \(follows ? "b" : "a") has the focus")
        expect(wm.focusedOutputForTests.name == (follows ? "Side" : "Main"),
               "\(name): focused \(wm.focusedOutputForTests.name)")
        if !follows { wm.handle(command); _ = pump() }
        expect(wm.focusedOutputForTests.name == "Side" && sim.activePid == a.pid,
               "\(name): the last window takes the focus with it, got \(wm.focusedOutputForTests.name)")
        expect(sim.activateFallbackCalls == 0, "\(name): Finder never gets the focus")
    }

    // The last tab isn't next to a display above, even one whose center is
    // further right.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, aboveScreen])
        wm.handle(.focusOutput(.named("Main"))); _ = pump()
        let a = add(sim, wm, "a"), b = add(sim, wm, "b"); _ = pump()
        wm.handle(.layout(.tabbed)); _ = pump()
        wm.handle(.focus(.right)); _ = pump()
        expect(wm.focusedOutputForTests.name == "Main" && wm.currentWorkspace.focusedWindow?.window == b,
               "tabs: focus right on the last tab does nothing")
        wm.handle(.move(.right)); _ = pump()
        expect(wm.currentWorkspace.allWindows.map(\.window) == [a, b], "tabs: move right on the last tab does nothing")
        wm.handle(.focusOutput(.direction(.up))); _ = pump()
        let c = add(sim, wm, "c"), d = add(sim, wm, "d"); _ = pump()
        wm.handle(.layout(.tabbed)); wm.handle(.focus(.left)); wm.handle(.focus(.left)); _ = pump()
        expect(wm.focusedOutputForTests.name == "Above" && wm.currentWorkspace.focusedWindow?.window == c,
               "tabs: focus left on the first tab does nothing")
        wm.handle(.focus(.down)); _ = pump()
        expect(wm.focusedOutputForTests.name == "Main", "tabs: focus down reaches the display below")
        wm.handle(.focus(.left)); wm.handle(.move(.up)); _ = pump()
        expect(wm.focusedOutputForTests.name == "Above" && wm.currentWorkspace.focusedWindow?.window == a,
               "tabs: a moves up with the focus")
        expect(wm.currentWorkspace.allWindows.map(\.window) == [c, a, d] && coveredTabs(sim, wm.currentWorkspace).isEmpty,
               "tabs: a opens as the active tab, after the one that was active")
        expect(sim.windows[a]!.frame == sim.windows[c]!.frame, "tabs: a has the size of the other tabs")
    }

    // A floating window goes to the same place on the other display, and fits.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, aboveScreen])
        let home = wm.focusedOutputForTests
        expect(home.name == "Above", "floating: Above comes first")
        let a = add(sim, wm, "a"); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        sim.setFrame(a, CGRect(x: 600, y: -900, width: 1500, height: 800)); _ = pump()
        expect(sim.windows[a]!.frame.width == 1500, "floating: a is wider than Main")
        wm.handle(.moveToOutput(.named("Main"))); _ = pump()
        let frame = sim.windows[a]!.frame
        expect(frame.width == mainScreen.frame.width && inside(frame, mainScreen.frame),
               "floating: a fits on Main, got \(frame)")
        expect(sim.activePid == a.pid, "floating: a keeps the focus")
        // To a workspace that isn't on screen, on the other display.
        wm.handle(.workspace(.named("3"))); _ = pump()
        _ = add(sim, wm, "c"); _ = pump()
        wm.handle(.moveWorkspaceToOutput(.named("Above"))); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()
        let b = add(sim, wm, "b"); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        for (workspace, display) in [("2", mainScreen), ("3", aboveScreen)] {
            wm.handle(.moveToWorkspace(.named(workspace))); _ = pump()
            wm.handle(.workspace(.named(workspace))); _ = pump()
            expect(inside(sim.windows[b]!.frame, display.frame),
                   "floating: b is on \(display.name) with workspace \(workspace), got \(sim.windows[b]!.frame)")
        }
        wm.handle(.fullscreenToggle); _ = pump()
        wm.handle(.moveWorkspaceToOutput(.named("Main"))); _ = pump()
        expect(sim.windows[b]!.frame == mainScreen.frame, "floating: b is fullscreen on Main, got \(sim.windows[b]!.frame)")
        wm.handle(.fullscreenToggle); _ = pump()
        expect(sim.windows[b]!.frame.height < 860 && inside(sim.windows[b]!.frame, mainScreen.frame),
               "floating: b leaves fullscreen on Main, got \(sim.windows[b]!.frame)")
    }

    // A floating window's app is busy while the window or its workspace moves.
    for (name, commands) in [("window", [Command.moveToOutput(.named("Main"))]),
                             ("workspace", [.moveWorkspaceToOutput(.named("Main"))]),
                             ("window to a hidden workspace", [.moveToWorkspace(.named("3"))])] {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, aboveScreen])
        wm.handle(.workspace(.named("3"))); _ = pump()
        _ = add(sim, wm, "c"); _ = pump()
        wm.handle(.moveWorkspaceToOutput(.named("Main"))); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        wm.handle(.focusOutput(.named("Above"))); _ = pump()
        let a = add(sim, wm, "a"); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        expect(inside(sim.windows[a]!.frame, aboveScreen.frame), "busy float (\(name)): a starts on Above")
        sim.unresponsivePids = [a.pid]
        for command in commands { wm.handle(command); _ = pump() }
        sim.unresponsivePids = []; _ = pump()
        if name.contains("hidden") { wm.handle(.workspace(.named("3"))); _ = pump() }
        expect(wm.focusedOutputForTests.name == "Main" && inside(sim.windows[a]!.frame, mainScreen.frame),
               "busy float (\(name)): a is on Main after its app answers, got \(sim.windows[a]!.frame)")
    }

    // A size check can come while an inactive tab is at `parkCorner`, before
    // shoji raises the active one, whose app doesn't have the focus.
    do {
        let (sim, wm, pump) = makeSim()
        let back = add(sim, wm, "back"), other = add(sim, wm, "other"); _ = pump()
        wm.handle(.focus(.left)); wm.handle(.split(.vertical)); wm.handle(.layout(.tabbed)); _ = pump()
        let front = add(sim, wm, "front"); _ = pump()
        wm.handle(.focus(.right)); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == other, "size check: other has the focus")
        wm.handle(.workspace(.named("3"))); _ = pump()
        wm.reconcileAfterWake(); _ = pump()
        sim.slowToShow = [back.pid, front.pid]
        var delayed: [() -> Void] = []
        let schedule = wm.scheduleAfter
        wm.scheduleAfter = { _, block in delayed.append(block) }
        wm.handle(.workspace(.named("1")))
        var sawParked = false
        for _ in 0..<4 {
            let blocks = delayed
            delayed.removeAll()
            for block in blocks { block() }
            guard wm.temporarilyParkedForTests.contains(back) else { continue }
            sawParked = true
            expect(sim.windows[back]!.frame.origin == wm.parkPointForTests,
                   "size check: back stays at the corner, got \(sim.windows[back]!.frame)")
        }
        expect(sawParked, "size check: back waits at the corner")
        wm.scheduleAfter = schedule
        sim.slowToShow = []
        for block in delayed { block() }
        _ = pump()
        expect(sim.windows[back]!.frame == sim.windows[front]!.frame && coveredTabs(sim, wm.currentWorkspace).isEmpty,
               "size check: back is behind front in the end")
    }

    // A display with a floating window disconnects. macOS gives its coordinates
    // to the other display.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        sim.asyncHides = true
        wm.handle(.focusOutput(.named("Side"))); _ = pump()
        let a = add(sim, wm, "a"); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        sim.setFrame(a, CGRect(x: 1500, y: 50, width: 1800, height: 1000)); _ = pump()
        let moved = ScreenInfo(id: 1, name: "Main", frame: CGRect(x: 1440, y: 25, width: 1440, height: 875),
                               full: CGRect(x: 1440, y: 0, width: 1440, height: 900))
        wm.screens = { [moved] }
        sim.displays = [moved.full]
        wm.screensChanged()
        sim.settleRequests(includingDeferredHides: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(sim.windows[a]!.frame.origin != wm.parkPointForTests && inside(sim.windows[a]!.frame, moved.frame),
               "disconnect: the floating window fits on Main, got \(sim.windows[a]!.frame)")
    }

    // A window that comes back from the corner of its display isn't checked.
    do {
        let (sim, wm, pump) = makeSim()
        let x = add(sim, wm, "x"); _ = pump()
        let y = sim.addWindow(title: "y", appName: "X", frame: CGRect(x: 0, y: 40, width: 600, height: 500),
                              heightGrid: 17, ownPid: x.pid)
        wm.manage(window: y, focusIt: true); _ = pump()
        wm.handle(.moveToWorkspace(.named("2"))); _ = pump()
        sim.resetCounters()
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(sim.setFrameCalls == 1, "one display: y gets its frame once, got \(sim.setFrameCalls)")
    }

    // The focused window closed without an event.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = add(sim, wm, "a"), b = add(sim, wm, "b", ownPid: a.pid); _ = pump()
        wm.handle(.moveToOutput(.direction(.right))); _ = pump()
        sim.vanish(a)
        wm.handle(.moveToWorkspace(.named("7"))); _ = pump()
        expect(wm.focusedOutputForTests.name == "Main" && sim.activePid == -1 && !sim.windows[b]!.hidden,
               "closed window: Finder gets the focus, got pid \(sim.activePid ?? 0)")
        expect(wm.leafOrderForTests().map(\.0) == ["1", "2"], "closed window: workspace 7 isn't made for it")
    }

    // The user drags a floating window to the other display.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = add(sim, wm, "a"), b = add(sim, wm, "b"); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        var isDown = true
        wm.isMouseDown = { isDown }
        sim.drag(b, to: CGPoint(x: 1300, y: 200))
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        expect(wm.focusedOutputForTests.name == "Main", "drag: nothing changes before the drop")
        sim.drag(b, to: CGPoint(x: 2000, y: 200))
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        isDown = false; _ = pump()
        expect(wm.focusedOutputForTests.name == "Side" && wm.currentWorkspace.focusedWindow?.window == b,
               "drag: b belongs to Side's workspace and keeps the focus")
        expect(sim.windows[b]!.frame.origin == CGPoint(x: 2000, y: 200), "drag: b stays where it was dropped")
        wm.handle(.focusOutput(.named("Main"))); wm.handle(.workspace(.named("3"))); _ = pump()
        expect(!sim.windows[b]!.hidden && sim.windows[a]!.hidden, "drag: b stays on screen when Main's workspace changes")
    }
}

private func testSweepEviction() {
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true)
        wm.manage(window: b, focusIt: false)
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == a, "a starts focused")
        sim.unresponsivePids.insert(a.pid)
        for _ in 0..<6 { wm.sweep(); _ = pump() }
        expect(allLeaves(of: wm.currentWorkspace.root).count == 2,
               "a busy-but-alive window is never evicted")
        expect(wm.currentWorkspace.focusedWindow?.window == a,
               "focus stays on the busy window, no random unfocus")
        sim.vanish(a)
        wm.sweep(); _ = pump()
        expect(allLeaves(of: wm.currentWorkspace.root).count == 1,
               "window-server death still evicts promptly")
    }

    // Closing a native tab (Ghostty, Terminal) destroys its AX element, but
    // CGWindowList still lists its window ID.
    do {
        let (sim, wm, pump) = makeSim()
        let keep = sim.addWindow(title: "keep", appName: "Ghostty",
                                 frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let tab = sim.addWindow(title: "tab", appName: "Ghostty",
                                frame: CGRect(x: 600, y: 40, width: 600, height: 500),
                                ownPid: keep.pid)
        wm.manage(window: keep, focusIt: true)
        wm.manage(window: tab, focusIt: false)
        _ = pump()
        expect(allLeaves(of: wm.currentWorkspace.root).count == 2, "tab: both windows tiled")

        sim.setValid(false, for: tab)
        expect(sim.isOSWindowAlive(id: sim.windows[tab]!.id),
               "tab: staged; the window server still reports the closed tab alive")

        wm.handleAX(.windowDestroyed(tab.element, tab.pid))
        _ = pump()
        expect(allLeaves(of: wm.currentWorkspace.root).count == 1,
               "tab: a closed tab leaves the tree, despite the window server")
        expect(wm.currentWorkspace.focusedWindow?.window == keep,
               "tab: focus goes to the surviving window")

        let (sim2, wm2, pump2) = makeSim()
        let k2 = sim2.addWindow(title: "keep", appName: "Ghostty",
                                frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let t2 = sim2.addWindow(title: "tab", appName: "Ghostty",
                                frame: CGRect(x: 600, y: 40, width: 600, height: 500),
                                ownPid: k2.pid)
        wm2.manage(window: k2, focusIt: true)
        wm2.manage(window: t2, focusIt: false)
        _ = pump2()
        sim2.setValid(false, for: t2)
        wm2.sweep(); _ = pump2()
        expect(allLeaves(of: wm2.currentWorkspace.root).count == 2,
               "tab: the lying window server buys a closed tab its strikes")
        wm2.sweep(); wm2.sweep(); _ = pump2()
        expect(allLeaves(of: wm2.currentWorkspace.root).count == 1,
               "tab: the sweep evicts a closed tab even with the event lost")
    }

    /// Delivers the events and runs the delayed work until shoji removes a
    /// window. Returns the total delay in seconds, or nil if no window was removed.
    func secondsToRemove(_ sim: SimBackend, _ wm: WindowManager) -> Double? {
        let count = wm.windowCountForTests
        var waited = 0.0
        var work: [(at: Double, run: () -> Void)] = []
        wm.scheduleAfter = { delay, block in work.append((waited + delay, block)) }
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        while wm.windowCountForTests == count {
            guard let next = work.indices.min(by: { work[$0].at < work[$1].at }) else { return nil }
            let (at, run) = work.remove(at: next)
            waited = at
            if waited >= 0.02 { sim.settleRequests() }
            run()
        }
        return waited
    }

    for released in [true, false] {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true)
        wm.manage(window: b, focusIt: true); _ = pump()
        sim.closeSlowly(b, released: released)
        let waited = secondsToRemove(sim, wm)
        expect(waited.map { $0 < 0.04 } ?? false,
               "close: the window leaves the tree once it's off the screen, got \(waited.map { "\($0) s" } ?? "never")")
    }

    // shoji handles the focus change of a close first, and the window is off
    // the screen by the time it handles the destroyed event.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true)
        wm.manage(window: b, focusIt: true); _ = pump()
        sim.closeSlowly(b, released: false)
        sim.settleRequests()
        let waited = secondsToRemove(sim, wm)
        expect(waited == 0, "close: a window already off the screen leaves the tree at once, "
               + "got \(waited.map { "\($0) s" } ?? "never")")
    }

    // macOS may not show the windows of a just-unhidden app yet.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        wm.handle(.workspace(.named("1")))
        sim.closeSlowly(a, released: false)
        sim.settleRequests()
        let waited = secondsToRemove(sim, wm)
        expect(waited.map { $0 > 0.4 } ?? false, "close: a window of a just-unhidden app gets time for a new element, "
               + "got \(waited.map { "\($0) s" } ?? "never")")
    }

    // A hidden app's windows are off screen, so that doesn't mean they closed.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        sim.closeSlowly(a, released: false)
        let waited = secondsToRemove(sim, wm)
        expect(waited.map { $0 > 0.4 } ?? false,
               "close: a window of a hidden app gets time for a new element, got \(waited.map { "\($0) s" } ?? "never")")
    }

    // The window leaves the screen before the app takes it off its list.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        sim.closeSlowly(a, released: false)
        sim.setValid(true, for: a)
        var checks = 0
        let schedule = wm.scheduleAfter
        wm.scheduleAfter = { delay, block in
            checks += 1
            if delay == 0.5 { sim.setValid(false, for: a) }
            schedule(delay, block)
        }
        wm.handleAX(sim.takePendingEvents()[0])
        _ = pump()
        expect(wm.windowCountForTests == 0, "close: checked again if the app still lists the window, \(checks) checks")
    }
}

private func testWorkspaceFocus() {
    // The focused window of a workspace closes while another one is shown, and
    // macOS doesn't send an event.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        sim.vanish(b)
        wm.handle(.workspace(.named("1"))); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == a && sim.frontmostPid() == a.pid,
               "focus: a workspace switch focuses the next window if the focused one has closed")
    }

    // The focus event of a new window comes before its created event. shoji
    // then focuses the window, which already has focus, so macOS doesn't send
    // another event. The user then opens another window of the app.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        sim.userActivates(a); _ = pump()
        for title in ["b", "c"] {
            let window = sim.addWindow(title: title, appName: "A",
                                       frame: CGRect(x: 0, y: 40, width: 600, height: 500), ownPid: a.pid)
            sim.refocusWithoutActivating(window)
            _ = pump()
            wm.handleAX(.windowCreated(window)); _ = pump()
            expect(wm.currentWorkspace.focusedWindow?.window == window && sim.focusedWindow(pid: a.pid) == window,
                   "focus: new window \(title) keeps the focus")
        }
        sim.refocusWithoutActivating(a); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == a, "focus: a click on another window of the app keeps the focus")
    }

    // A lone window on ws 1 while the user switches to the empty ws 2 and
    // ws 3, and back.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "AppA",
                              frame: CGRect(x: 0, y: 40, width: 700, height: 500))
        wm.manage(window: a, focusIt: true)
        _ = pump()
        let home = sim.windows[a]!.frame
        sim.resetCounters()

        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(sim.windows[a]!.hidden, "walk: hidden on ws2")
        wm.handle(.workspace(.named("3")))
        _ = pump()
        expect(wm.currentWorkspace.name == "3" && wm.currentWorkspace.isEmpty,
               "walk: ws3 is empty")
        expect(sim.windows[a]!.hidden, "walk: STAYS hidden on ws3")

        // On cmd-tab, macOS shows a hidden app's window at its current frame,
        // before shoji can move it.
        expect(sim.windows[a]!.frame == home && wm.temporarilyParkedForTests.isEmpty,
               "walk: the window of a hidden app is in its position, got \(sim.windows[a]!.frame)")

        wm.handle(.workspace(.named("1")))
        _ = pump()
        expect(!sim.windows[a]!.hidden, "walk: unhidden on return, without the sweep")
        expect(sim.windows[a]!.frame == home, "walk: restored to its tile")
        expect(sim.visibleMoves == sim.visibleExits,
               "walk: shoji does not move a window in view, got \(sim.visibleMoves) move(s), \(sim.visibleExits) exit(s)")
    }

    // Each workspace has its own focused window, as in i3.
    do {
        let (sim, wm, pump) = makeSim()
        let a1 = sim.addWindow(title: "a1", appName: "AppA",
                               frame: CGRect(x: 0, y: 40, width: 700, height: 500))
        wm.manage(window: a1, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        let b1 = sim.addWindow(title: "b1", appName: "AppB",
                               frame: CGRect(x: 0, y: 40, width: 350, height: 500))
        wm.manage(window: b1, focusIt: true)
        _ = pump()
        let b2 = sim.addWindow(title: "b2", appName: "AppB",
                               frame: CGRect(x: 350, y: 40, width: 350, height: 500),
                               ownPid: b1.pid)
        wm.manage(window: b2, focusIt: true)
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == b2, "staged: b2 is focused on ws2")

        wm.handle(.workspace(.named("1")))
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == b2,
               "ws2 remembers b2 across a round trip, got "
               + (wm.currentWorkspace.focusedWindow.map { sim.title(of: $0.window) ?? "?" } ?? "nothing"))
        expect(sim.focusedWindow(pid: b1.pid) == b2,
               "...and the OS is actually focused on it, not merely our record")
    }

    // An app that keeps its own focused window (b1), whichever window shoji focuses.
    do {
        let (sim, wm, pump) = makeSim()
        let a1 = sim.addWindow(title: "a1", appName: "AppA",
                               frame: CGRect(x: 0, y: 40, width: 700, height: 500))
        wm.manage(window: a1, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        let b1 = sim.addWindow(title: "b1", appName: "Stubborn",
                               frame: CGRect(x: 0, y: 40, width: 350, height: 500),
                               declinesFocus: true)
        wm.manage(window: b1, focusIt: true)
        _ = pump()
        let b2 = sim.addWindow(title: "b2", appName: "Stubborn",
                               frame: CGRect(x: 350, y: 40, width: 350, height: 500),
                               ownPid: b1.pid, declinesFocus: true)
        wm.manage(window: b2, focusIt: true)
        _ = pump()
        wm.currentWorkspace.recordFocus(wm.currentWorkspace.allWindows.first { $0.window == b2 }!)

        wm.handle(.workspace(.named("1")))
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == b2,
               "a declining app cannot overwrite the workspace's focus memory, got "
               + (wm.currentWorkspace.focusedWindow.map { sim.title(of: $0.window) ?? "?" } ?? "nothing"))
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a1 = sim.addWindow(title: "a1", appName: "AppA",
                               frame: CGRect(x: 0, y: 40, width: 700, height: 500))
        wm.manage(window: a1, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        let steam = sim.addWindow(title: "Steam", appName: "Steam",
                                  frame: CGRect(x: 200, y: 100, width: 900, height: 600),
                                  refusesHide: true)
        wm.manage(window: steam, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("3")))
        _ = pump()
        expect(wm.currentWorkspace.name == "3", "ended on workspace 3")
        let corner = wm.parkPointForTests
        let steamFrame = sim.windows[steam]!.frame
        expect(steamFrame.origin == corner,
               "hide-refusing app is corner-parked, got \(steamFrame.origin) vs \(corner)")
    }
}

/// A switch to a workspace shows an app's windows behind the focused window
/// from the start.
private func testUnhideOrder() {
    let frame = CGRect(x: 0, y: 40, width: 700, height: 500)
    /// Workspace 1 with windows of three apps, `front` focused, and the user on
    /// workspace 2, in an app that doesn't hide.
    func stage(_ layout: LayoutArg) -> (SimBackend, WindowManager, () -> Int, [AXWindow]) {
        let (sim, wm, pump) = makeSim()
        let windows = ["left", "front", "right"].map { sim.addWindow(title: $0, appName: $0, frame: frame) }
        for w in windows { wm.manage(window: w, focusIt: true) }
        wm.handle(.layout(layout)); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let steam = sim.addWindow(title: "Steam", appName: "Steam", frame: frame, refusesHide: true)
        wm.manage(window: steam, focusIt: true); _ = pump()
        expect(windows.allSatisfy { sim.windows[$0]!.hidden } && sim.frontmostPid() == steam.pid,
               "unhide order: staged on ws 2\n\(wm.debugSnapshot())")
        sim.resetCounters()
        return (sim, wm, pump, windows)
    }

    do {
        let (sim, wm, pump, w) = stage(.tabbed)
        wm.handle(.workspace(.named("1")))
        expect(sim.unhides.map(\.pid) == [w[1].pid],
               "tabs: only the active tab's app is unhidden at first, got \(sim.unhides)")
        deliverActivation(sim, wm)
        expect(!wm.awaitingArrivalForTests, "tabs: the activation ends the wait")
        _ = pump()
        expect(Set(sim.unhides.dropFirst().map(\.pid)) == [w[0].pid, w[2].pid]
                && sim.unhides.dropFirst().allSatisfy { $0.active == w[1].pid },
               "tabs: the other apps are unhidden while the active tab's app is active, got \(sim.unhides)")
    }

    do {
        let (sim, wm, pump, w) = stage(.splitH)
        wm.handle(.workspace(.named("1")))
        expect(Set(sim.unhides.map(\.pid)) == Set(w.map(\.pid)),
               "split: windows that don't overlap don't wait, got \(sim.unhides)")
        _ = pump()
    }

    // macOS ignores the focus request.
    do {
        let (sim, wm, pump, w) = stage(.tabbed)
        sim.ignoresActivation = [w[1].pid]
        heldHidesMustSettle = false
        defer { heldHidesMustSettle = true }
        wm.handle(.workspace(.named("1"))); _ = pump()
        expect(w.allSatisfy { !sim.windows[$0]!.hidden },
               "tabs, no activation: every app is unhidden anyway\n\(wm.debugSnapshot())")
    }

    // The user goes to another tab before the first app is active.
    do {
        let (sim, wm, pump, w) = stage(.tabbed)
        wm.handle(.workspace(.named("1")))
        sim.settleRequests()
        wm.handle(.focus(.right))
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        expect(wm.awaitingArrivalForTests, "tabs, fast focus: a report of the first app doesn't end the wait")
        deliverActivation(sim, wm)
        _ = pump()
        expect(sim.unhides.filter { $0.pid == w[0].pid }.map(\.active) == [w[2].pid],
               "tabs, fast focus: the app behind waits for the chosen tab's app, got \(sim.unhides)")
        expect(w.allSatisfy { !sim.windows[$0]!.hidden } && sim.frontmostPid() == w[2].pid
                && wm.currentWorkspace.focusedWindow?.window == w[2],
               "tabs, fast focus: the chosen tab has the focus\n\(wm.debugSnapshot())")
    }

    // The user leaves and comes back before the other workspace's app is active.
    do {
        let (sim, wm, pump, w) = stage(.tabbed)
        wm.handle(.workspace(.named("1"))); _ = pump()
        wm.handle(.workspace(.named("2")))
        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        expect(wm.awaitingArrivalForTests && !sim.unhides.contains { $0.pid == w[0].pid || $0.pid == w[2].pid },
               "tabs, fast return: the apps behind wait, got \(sim.unhides)")
        _ = pump()
        expect(w.allSatisfy { !sim.windows[$0]!.hidden }, "tabs, fast return: every app is unhidden")
    }

    // The focused app also has a window on the workspace the user leaves, so
    // shoji hides the active app and focuses it again.
    do {
        let (sim, wm, pump) = makeSim()
        let behind = sim.addWindow(title: "behind", appName: "Behind", frame: frame)
        let front = sim.addWindow(title: "front", appName: "Front", frame: frame)
        for w in [behind, front] { wm.manage(window: w, focusIt: true) }
        wm.handle(.layout(.tabbed)); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let other = sim.addWindow(title: "other", appName: "Front", frame: frame, ownPid: front.pid)
        wm.manage(window: other, focusIt: true); _ = pump()
        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        expect(wm.awaitingArrivalForTests && sim.unhides.map(\.pid) == [front.pid],
               "tabs, app on both workspaces: the app behind waits, got \(sim.unhides)")
        _ = pump()
        expect(!sim.windows[behind]!.hidden && sim.frontmostPid() == front.pid,
               "tabs, app on both workspaces: both apps are on screen\n\(wm.debugSnapshot())")
    }

    // Tabs A, B and a vertical split of C1 and C2.
    for focusedTitle in ["C1", "C2"] {
        let (sim, wm, pump) = makeSim()
        let w = ["A", "B", "C1", "C2"].map { sim.addWindow(title: $0, appName: $0, frame: frame) }
        for window in w[...2] { wm.manage(window: window, focusIt: true); _ = pump() }
        wm.handle(.layout(.tabbed)); _ = pump()
        wm.handle(.split(.vertical))
        wm.manage(window: w[3], focusIt: true); _ = pump()
        if focusedTitle == "C1" { wm.handle(.focus(.up)); _ = pump() }
        let homes = w.map { sim.windows[$0]!.frame }
        expect(wm.currentWorkspace.focusedWindow?.lastKnownTitle == focusedTitle
                && homes[0].intersects(homes[2]) && homes[0].intersects(homes[3]) && !homes[2].intersects(homes[3]),
               "split in a tab: staged with \(focusedTitle) focused\n\(wm.debugSnapshot())")
        wm.handle(.workspace(.named("2"))); _ = pump()
        let other = sim.addWindow(title: "other", appName: "Other", frame: frame)
        wm.manage(window: other, focusIt: true); _ = pump()

        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        var flashes: [String] = []
        sim.onShow = { flashes += coveredTabs(sim, wm.currentWorkspace) }
        _ = pump()
        sim.onShow = nil
        expect(coveredTabs(sim, wm.currentWorkspace).isEmpty,
               "split in a tab, \(focusedTitle) focused: got \(coveredTabs(sim, wm.currentWorkspace))")
        expect(flashes.isEmpty, "split in a tab, \(focusedTitle) focused: on the way, got \(flashes)")
        expect(w.map { sim.windows[$0]!.frame } == homes && w.allSatisfy { !sim.windows[$0]!.hidden },
               "split in a tab, \(focusedTitle) focused: each window is in its position\n\(wm.debugSnapshot())")
        expect(sim.frontmostPid() == w[focusedTitle == "C1" ? 2 : 3].pid,
               "split in a tab: \(focusedTitle) has the focus again")
    }

    // An inactive tab's app takes longer to show its window than shoji waits.
    do {
        let (sim, wm, pump) = makeSim()
        let w = ["A", "C1", "C2"].map { sim.addWindow(title: $0, appName: $0, frame: frame) }
        for window in w[...1] { wm.manage(window: window, focusIt: true); _ = pump() }
        wm.handle(.layout(.tabbed)); _ = pump()
        wm.handle(.split(.vertical))
        wm.manage(window: w[2], focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        sim.slowToShow = [w[0].pid]
        wm.handle(.workspace(.named("1")))
        // The pump stops after 25 steps, and shoji looks 30 times.
        for _ in 0..<3 { _ = pump() }
        wm.sweep(); _ = pump()
        sim.slowToShow = []
        _ = pump()
        expect(coveredTabs(sim, wm.currentWorkspace) == ["A covers C1"],
               "late window: staged, got \(coveredTabs(sim, wm.currentWorkspace))\n\(wm.debugSnapshot())")
        wm.sweep(); _ = pump()
        expect(coveredTabs(sim, wm.currentWorkspace).isEmpty,
               "late window: the sweep raises the split, got \(coveredTabs(sim, wm.currentWorkspace))")
    }

    // The focused app is active before its window shows (Stardew Valley), and
    // its workspace also has an app that doesn't hide.
    for shownBySweep in [false, true] {
        let (sim, wm, pump) = makeSim()
        let steam = sim.addWindow(title: "Steam", appName: "Steam", frame: frame, refusesHide: true)
        let game = sim.addWindow(title: "game", appName: "game", frame: frame)
        for window in [steam, game] { wm.manage(window: window, focusIt: true); _ = pump() }
        wm.handle(.layout(.tabbed)); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        // The terminal isn't frontmost when shoji leaves workspace 2.
        let left = ["terminal", "browser"].map { sim.addWindow(title: $0, appName: $0, frame: frame) }
        for window in left { wm.manage(window: window, focusIt: true); _ = pump() }
        wm.sweep(); _ = pump()

        sim.slowToShow = [game.pid]
        sim.resetCounters()
        heldHidesMustSettle = false
        defer { heldHidesMustSettle = true }
        wm.handle(.workspace(.named("1")))
        deliverActivation(sim, wm)
        if shownBySweep {
            // The pump stops after 25 steps, and shoji looks 30 times.
            for _ in 0..<3 { _ = pump() }
            wm.sweep(); _ = pump()
        }
        expect(sim.frontmostPid() == game.pid && left.allSatisfy { !sim.windows[$0]!.hidden },
               "game shows late: shoji doesn't hide the apps it left yet\n\(wm.debugSnapshot())")
        sim.slowToShow = []
        _ = pump()
        if shownBySweep { wm.sweep(); _ = pump() }
        expect(left.allSatisfy { sim.windows[$0]!.hidden } && wm.heldHidePidsForTests.isEmpty,
               "game shows late: then shoji hides them\n\(wm.debugSnapshot())")
        expect(sim.frontmostPid() == game.pid && wm.currentWorkspace.focusedWindow?.window == game,
               "game shows late: it keeps the focus\n\(wm.debugSnapshot())")
        expect(sim.focusCalls == 1, "game shows late: shoji requests focus once, got \(sim.focusCalls)")
    }

    // The frontmost app has windows on both workspaces, so shoji hides it to
    // move them, and macOS then activates any other app still on screen.
    do {
        let (sim, wm, pump) = makeSim()
        let both = sim.addWindow(title: "both 1", appName: "both", frame: frame)
        let target = sim.addWindow(title: "target", appName: "target", frame: frame)
        for window in [both, target] { wm.manage(window: window, focusIt: true); _ = pump() }
        wm.handle(.workspace(.named("2"))); _ = pump()
        let beside = sim.addWindow(title: "beside", appName: "beside", frame: frame)
        wm.manage(window: beside, focusIt: true); _ = pump()
        let front = sim.addWindow(title: "both 2", appName: "both", frame: frame, ownPid: both.pid)
        wm.manage(window: front, focusIt: true); _ = pump()
        expect(sim.frontmostPid() == both.pid, "app on both: staged\n\(wm.debugSnapshot())")
        wm.handle(.workspace(.named("1")))
        expect(sim.windows[beside]!.hidden, "app on both: the app beside it is hidden before it")
        _ = pump()
        expect(wm.currentWorkspace.name == "1" && sim.frontmostPid() == target.pid,
               "app on both: the switch ends on the target\n\(wm.debugSnapshot())")
    }

    // The focus is beside the tabs, so no app waits for the focused one. A
    // relayout runs before the windows show.
    do {
        let (sim, wm, pump) = makeSim()
        let w = ["side", "front", "back"].map { sim.addWindow(title: $0, appName: $0, frame: frame) }
        for window in w[...1] { wm.manage(window: window, focusIt: true); _ = pump() }
        wm.handle(.split(.horizontal)); wm.handle(.layout(.tabbed)); _ = pump()
        wm.manage(window: w[2], focusIt: true); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == w[0]
                && sim.windows[w[1]]!.frame == sim.windows[w[2]]!.frame,
               "focus beside tabs: staged\n\(wm.debugSnapshot())")
        wm.handle(.workspace(.named("2"))); _ = pump()
        wm.handle(.workspace(.named("1")))
        wm.handleAX(.minimizeChanged(w[0]))
        var flashes: [String] = []
        sim.onShow = { flashes += coveredTabs(sim, wm.currentWorkspace) }
        _ = pump()
        sim.onShow = nil
        expect(flashes.isEmpty, "focus beside tabs: on the way, got \(flashes)")
        expect(coveredTabs(sim, wm.currentWorkspace).isEmpty,
               "focus beside tabs: got \(coveredTabs(sim, wm.currentWorkspace))")
    }

    // The user goes to an inactive tab, leaves, or quits shoji before that tab's
    // window is back in its position.
    for action in ["tab switch", "leave", "quit"] {
        let (sim, wm, pump) = makeSim()
        let w = ["A", "C1", "C2"].map { sim.addWindow(title: $0, appName: $0, frame: frame) }
        for window in w[...1] { wm.manage(window: window, focusIt: true); _ = pump() }
        wm.handle(.layout(.tabbed)); _ = pump()
        wm.handle(.split(.vertical))
        wm.manage(window: w[2], focusIt: true); _ = pump()
        let homes = w.map { sim.windows[$0]!.frame }
        wm.handle(.workspace(.named("2"))); _ = pump()
        let other = sim.addWindow(title: "other", appName: "Other", frame: frame)
        wm.manage(window: other, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1")))
        var acted = false
        sim.onShow = {
            guard !acted, sim.windows[w[0]]!.frame.origin == wm.parkPointForTests else { return }
            acted = true
            switch action {
            case "tab switch": wm.handle(.focus(.left))
            case "leave": wm.handle(.workspace(.named("2")))
            default:
                wm.prepareToExit()
                expect(w.map { sim.windows[$0]!.frame } == homes, "split in a tab, quit: each window is in its position")
            }
        }
        _ = pump()
        sim.onShow = nil
        guard action != "quit" else {
            expect(acted, "split in a tab, quit: staged; A is at parkCorner when it shows")
            continue
        }
        let leaves = action == "leave"
        let label = "split in a tab, fast \(action)"
        expect(acted, "\(label): staged; A is at parkCorner when it shows")
        expect(wm.currentWorkspace.name == (leaves ? "2" : "1")
                && wm.currentWorkspace.focusedWindow?.window == (leaves ? other : w[0]),
               "\(label): the user's command wins\n\(wm.debugSnapshot())")
        expect(w.map { sim.windows[$0]!.frame } == homes, "\(label): each window is in its position,"
               + " got \(w.map { sim.windows[$0]!.frame })\n\(wm.debugSnapshot())")
        expect(coveredTabs(sim, wm.currentWorkspace).isEmpty,
               "\(label): got \(coveredTabs(sim, wm.currentWorkspace))")
    }

    // The other display shows a split of Finder windows in a tab, and Finder
    // focuses a window that shoji raises.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        let f1 = sim.addWindow(title: "f1", appName: "Finder", frame: frame, raiseFocuses: true)
        let f2 = sim.addWindow(title: "f2", appName: "Finder", frame: frame, ownPid: f1.pid, raiseFocuses: true)
        sim.finderPid = f1.pid
        wm.manage(window: f1, focusIt: true); _ = pump()
        wm.handle(.layout(.tabbed)); wm.handle(.split(.vertical)); _ = pump()
        wm.manage(window: f2, focusIt: true); _ = pump()
        wm.handle(.focusOutput(.direction(.left))); _ = pump()
        let editor = sim.addWindow(title: "editor", appName: "Editor", frame: frame)
        wm.manage(window: editor, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("9"))); _ = pump()
        expect(wm.currentWorkspace.name == "9" && wm.focusedOutputForTests.name == "Main",
               "empty workspace: the focus stays on its display\n\(wm.debugSnapshot())")
    }

    // The user leaves again before the first app is active.
    do {
        let (sim, wm, pump, w) = stage(.tabbed)
        wm.handle(.workspace(.named("1")))
        wm.handle(.workspace(.named("3")))
        expect(!wm.awaitingArrivalForTests, "tabs, fast leave: an empty workspace doesn't wait")
        _ = pump()
        expect(w.allSatisfy { sim.windows[$0]!.hidden }, "tabs, fast leave: every app is hidden")
    }
}

private func testAppsThatRefuseToHide() {
    // Hiding the frontmost app makes macOS activate another visible app. Here
    // that's Steam, parked because it refuses to hide.
    do {
        let (sim, wm, pump) = makeSim()
        let a1 = sim.addWindow(title: "a1", appName: "AppA",
                               frame: CGRect(x: 0, y: 40, width: 700, height: 500))
        wm.manage(window: a1, focusIt: true)
        _ = pump()

        wm.handle(.workspace(.named("2")))
        _ = pump()
        let b1 = sim.addWindow(title: "b1", appName: "AppB",
                               frame: CGRect(x: 0, y: 40, width: 700, height: 500))
        wm.manage(window: b1, focusIt: true)
        _ = pump()

        wm.handle(.workspace(.named("3")))
        _ = pump()
        let steam = sim.addWindow(title: "Steam", appName: "Steam",
                                  frame: CGRect(x: 200, y: 100, width: 900, height: 600),
                                  refusesHide: true)
        wm.manage(window: steam, focusIt: true)
        _ = pump()

        wm.handle(.workspace(.named("1")))
        _ = pump()
        expect(wm.currentWorkspace.name == "1", "promotion: on ws1 before the switch")
        expect(sim.frontmostPid() == a1.pid, "promotion: AppA is frontmost on ws1")
        // The sweep clears the stale `expectedFallout` entries.
        wm.sweep()
        _ = pump()

        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(wm.currentWorkspace.name == "2",
               "promotion: mod-2 switches to ws2, not \(wm.currentWorkspace.name)"
               + "; macOS promoted the parked refuser and follow-focus chased it")

        // `switchTo` also hides the destination app to re-frame its windows,
        // and that hide can take effect after the unhide.
        sim.asyncHides = true
        wm.handle(.workspace(.named("1")))
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(sim.frontmostPid() == b1.pid, "ping-pong: AppB is frontmost on ws2")
        sim.settleRequests(includingDeferredHides: true)
        _ = pump()
        expect(wm.currentWorkspace.name == "2",
               "ping-pong: a stale hide's promotion must not switch workspaces, "
               + "got ws \(wm.currentWorkspace.name)")
        expect(!sim.isAppHidden(pid: b1.pid),
               "ping-pong: the buried window's app is unhidden again")
        expect(sim.frontmostPid() == b1.pid,
               "ping-pong: and refocused, so macOS is not asked to pick again")

        // Steam's activation arrives after shoji's focus request has completed,
        // and the tap reports no cmd-tab.
        sim.asyncHides = false
        wm.handle(.workspace(.named("1")))
        _ = pump()
        expect(wm.currentWorkspace.name == "1", "late promotion: staged on ws1")
        sim.userActivates(steam)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "a hide-refuser never drags the user to its workspace, got ws \(wm.currentWorkspace.name)")
        expect(sim.frontmostPid() == a1.pid,
               "...and shoji takes focus back, so the user does not type into a parked window")

        // A switch to Steam's workspace unparks Steam, and Steam activates
        // itself.
        let w3 = sim.addWindow(title: "w3", appName: "AppC",
                               frame: CGRect(x: 0, y: 40, width: 700, height: 500))
        wm.handle(.workspace(.named("3")))
        _ = pump()
        wm.manage(window: w3, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("1")))
        _ = pump()
        expect(wm.currentWorkspace.name == "1", "arrival: staged back on ws1")

        wm.handle(.workspace(.named("3")))
        sim.userActivates(steam)
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == w3,
               "arriving on ws3 keeps the window the user chose, not Steam's, got "
               + (wm.currentWorkspace.focusedWindow.map { sim.title(of: $0.window) ?? "?" } ?? "nothing"))
        expect(sim.frontmostPid() == w3.pid,
               "...and the OS is focused on it, not on Steam")

        // Steam posts activation events continuously.
        wm.handle(.workspace(.named("1")))
        _ = pump()
        sim.resetCounters()
        for _ in 0..<6 {
            sim.userActivates(steam)
            _ = pump()
        }
        expect(sim.focusCalls <= 2,
               "a refuser's event storm costs at most one focus request per sweep, got \(sim.focusCalls)")
        expect(wm.currentWorkspace.name == "1", "...and still never moves the user")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let steam = sim.addWindow(title: "Steam", appName: "Steam",
                                  frame: CGRect(x: 200, y: 100, width: 900, height: 600),
                                  refusesHide: true)
        wm.manage(window: steam, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        wm.handle(.workspace(.named("1")))
        _ = pump()
        expect(sim.windows[steam]!.frame.origin != wm.parkPointForTests,
               "repeat-refuser: restored to its tile on return")

        wm.handle(.workspace(.named("2")))
        expect(sim.windows[steam]!.frame.origin == wm.parkPointForTests,
               "repeat-refuser: a known refuser is parked during the switch, "
               + "not \(sim.windows[steam]!.frame.origin)")
        _ = pump()
    }

    do {
        var store = Set<String>()
        let (sim1, wm1, pump1) = makeSim()
        wm1.loadResistantNames = { store }
        wm1.saveResistantNames = { store = $0 }
        let s1 = sim1.addWindow(title: "Steam", appName: "Steam",
                                frame: CGRect(x: 200, y: 100, width: 900, height: 600),
                                refusesHide: true)
        wm1.manage(window: s1, focusIt: true)
        _ = pump1()
        wm1.handle(.workspace(.named("2")))
        _ = pump1()
        expect(store.contains("Steam"), "persistence: the verdict is saved, got \(store)")

        let (sim2, wm2, pump2) = makeSim()
        wm2.loadResistantNames = { store }
        wm2.saveResistantNames = { store = $0 }
        let s2 = sim2.addWindow(title: "Steam", appName: "Steam",
                                frame: CGRect(x: 200, y: 100, width: 900, height: 600),
                                refusesHide: true)
        wm2.manage(window: s2, focusIt: true)
        _ = pump2()
        wm2.handle(.workspace(.named("2")))
        expect(sim2.windows[s2]!.frame.origin == wm2.parkPointForTests,
               "persistence: a fresh run parks a known refuser during its first switch")
        _ = pump2()
    }

    // shoji still requests a hide from an app in `hideResistant`; once one
    // takes effect, `hideTookEffect` removes the app from `hideResistant` and from
    // the saved names.
    do {
        var store = Set<String>()
        let (sim, wm, pump) = makeSim()
        wm.loadResistantNames = { store }
        wm.saveResistantNames = { store = $0 }
        let a = sim.addWindow(title: "a", appName: "AppA",
                              frame: CGRect(x: 0, y: 40, width: 700, height: 500),
                              refusesHide: true)
        wm.manage(window: a, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        wm.handle(.workspace(.named("1")))
        _ = pump()

        sim.setRefusesHide(false, for: a)
        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(sim.windows[a]!.hidden, "forgiveness: the probe hide took effect")
        expect(!store.contains("AppA"),
               "forgiveness: the durable verdict is disproven too, got \(store)")
        wm.handle(.workspace(.named("1")))
        _ = pump()

        let home = sim.windows[a]!.frame
        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(sim.windows[a]!.frame == home,
               "forgiveness: a recovered app is hidden cleanly, not left in the corner "
               + "(got \(sim.windows[a]!.frame))")
        expect(sim.windows[a]!.hidden, "forgiveness: hidden on later departures")
    }

    // One app with windows on two workspaces.
    do {
        let (sim, wm, pump) = makeSim()
        let f1 = sim.addWindow(title: "f1", appName: "Firefox",
                               frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        wm.manage(window: f1, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        let f2 = sim.addWindow(title: "f2", appName: "Firefox",
                               frame: CGRect(x: 100, y: 90, width: 800, height: 600),
                               ownPid: f1.pid)
        wm.manage(window: f2, focusIt: true)
        _ = pump()
        let f2Home = sim.windows[f2]!.frame

        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        _ = pump()
        expect(wm.currentWorkspace.name == "1", "mixed-app: back on 1")
        expect(sim.visibleMoves == sim.visibleExits,
               "mixed-app switch does not move a window into view, got \(sim.visibleMoves) move(s),"
               + " \(sim.visibleExits) exit(s)")
        expect(!sim.windows[f1]!.hidden, "f1 visible on its workspace")
        expect(sim.windows[f1]!.frame.origin != wm.parkPointForTests,
               "f1 restored to its tile, not the corner")

        sim.resetCounters()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(sim.visibleMoves == sim.visibleExits,
               "return switch does not move a window into view, got \(sim.visibleMoves) move(s),"
               + " \(sim.visibleExits) exit(s)")
        expect(!sim.windows[f2]!.hidden && sim.windows[f2]!.frame == f2Home,
               "f2 reappears exactly in place")
    }
}

private func testFinderStandIn() {
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 500, y: 40, width: 500, height: 500))
        let c = sim.addWindow(title: "c", appName: "C", frame: CGRect(x: 250, y: 40, width: 500, height: 500))
        for w in [a, b, c] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        wm.handle(.focus(.left))
        wm.handle(.focus(.left))
        _ = pump()
        wm.handle(.workspace(.named("5")))
        expect(pump() < 25, "empty-workspace switch reaches quiescence")
        expect(wm.currentWorkspace.name == "5",
               "switch ends on the empty workspace, got \(wm.currentWorkspace.name)")
        let visible = sim.windows.values.filter { !$0.hidden }
        expect(visible.isEmpty,
               "no windows remain visible on an empty workspace, got \(visible.map(\.title))")
    }

    // shoji activates Finder on an empty workspace, and Finder can also have a
    // tiled window, here on ws 1.
    do {
        let (sim, wm, pump) = makeSim()
        let term = sim.addWindow(title: "zsh", appName: "Ghostty",
                                 frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        let folder = sim.addWindow(title: "static", appName: "Finder",
                                   frame: CGRect(x: 500, y: 40, width: 500, height: 500))
        let editor = sim.addWindow(title: "main.swift", appName: "Zed",
                                   frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        sim.finderPid = folder.pid
        wm.manage(window: folder, focusIt: true)
        wm.manage(window: term, focusIt: true)
        wm.handle(.workspace(.named("2")))
        _ = pump()
        wm.manage(window: editor, focusIt: true)
        wm.handle(.workspace(.named("1")))
        _ = pump()
        let home = sim.windows[folder]!.frame
        let corner = wm.parkPointForTests
        func offScreen(_ w: AXWindow) -> Bool {
            sim.windows[w]!.hidden || sim.windows[w]!.frame.origin == corner
        }

        // Hides take effect late here, so a hide of Finder would take effect
        // after Finder is frontmost.
        sim.asyncHides = true
        sim.resetCounters()
        wm.handle(.workspace(.named("3")))
        expect(pump() < 25, "stand-in: switch to an empty workspace reaches quiescence")
        sim.asyncHides = false
        sim.settleRequests(includingDeferredHides: true)
        _ = pump()
        expect(sim.focusedWindowCalls == 0,
               "stand-in: the fallback's answer doesn't cost a focused-window read, got \(sim.focusedWindowCalls)")
        expect(wm.currentWorkspace.name == "3",
               "stand-in: shoji stays on the empty workspace, got \(wm.currentWorkspace.name)")
        expect(offScreen(folder) && offScreen(term),
               "stand-in: nothing from ws 1 remains on screen")
        expect(sim.activePid == folder.pid, "stand-in: Finder is frontmost, got \(sim.activePid ?? 0)")
        expect(!sim.windows[folder]!.hidden,
               "stand-in: Finder is not hidden; a hidden app cannot be frontmost")

        sim.refocusWithoutActivating(folder)
        _ = pump()
        expect(wm.currentWorkspace.name == "3",
               "stand-in: Finder's own focus noise does not move the user")

        sim.resetCounters()
        wm.handle(.workspace(.named("4")))
        _ = pump()
        expect(wm.currentWorkspace.name == "4" && offScreen(folder) && sim.activePid == folder.pid,
               "stand-in: survives an empty-to-empty switch")
        expect(sim.activateFallbackCalls == 0,
               "stand-in: no second activation for an already-frontmost Finder, got \(sim.activateFallbackCalls)")

        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(sim.windows[folder]!.hidden, "stand-in: hidden once it no longer stands in")
        expect(sim.activePid == editor.pid, "stand-in: the editor is frontmost on ws 2")
        wm.handle(.workspace(.named("4")))
        _ = pump()

        wm.handle(.workspace(.named("1")))
        _ = pump()
        expect(wm.currentWorkspace.name == "1", "stand-in: returns to ws 1")
        expect(!sim.windows[folder]!.hidden && sim.windows[folder]!.frame == home,
               "stand-in: Finder's window is back in its tile")
        expect(!sim.windows[term]!.hidden, "stand-in: the terminal is back too")

        wm.handle(.workspace(.named("3")))
        _ = pump()
        sim.cmdTabToHidden(term)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "stand-in: a real cmd-tab is still followed, got \(wm.currentWorkspace.name)")
        expect(sim.windows[folder]!.frame == home && !sim.windows[folder]!.hidden,
               "stand-in: Finder's window is restored alongside the cmd-tabbed app")
    }

    // Moving or closing the last window also activates Finder, here an app
    // with windows off screen.
    do {
        let (sim, wm, pump) = makeSim()
        let folder = sim.addWindow(title: "static", appName: "Finder",
                                   frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        let other = sim.addWindow(title: "docs", appName: "Finder",
                                  frame: CGRect(x: 500, y: 40, width: 500, height: 500), ownPid: folder.pid)
        sim.finderPid = folder.pid
        wm.manage(window: folder, focusIt: true)
        wm.manage(window: other, focusIt: true)
        _ = pump()
        let corner = wm.parkPointForTests
        func offScreen(_ w: AXWindow) -> Bool {
            sim.windows[w]!.hidden || sim.windows[w]!.frame.origin == corner
        }

        wm.handle(.moveToWorkspace(.named("2")))
        wm.handle(.moveToWorkspace(.named("2")))
        _ = pump()
        expect(wm.currentWorkspace.name == "1" && wm.currentWorkspace.isEmpty,
               "stand-in/move: still on the emptied workspace")
        expect(offScreen(folder) && offScreen(other), "stand-in/move: the moved windows are off screen")
        expect(sim.activePid == folder.pid, "stand-in/move: Finder is frontmost")
        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(!sim.windows[folder]!.hidden && !sim.windows[other]!.hidden
               && sim.windows[folder]!.frame.origin != corner && sim.windows[other]!.frame.origin != corner,
               "stand-in/move: both windows shown on ws 2")

        let term = sim.addWindow(title: "zsh", appName: "Ghostty",
                                 frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        wm.handle(.workspace(.named("3")))
        _ = pump()
        wm.manage(window: term, focusIt: true)
        _ = pump()
        expect(sim.windows[folder]!.hidden, "stand-in/close: Finder hidden behind the terminal")
        wm.handle(.kill)
        _ = pump()
        expect(wm.currentWorkspace.name == "3" && wm.currentWorkspace.isEmpty,
               "stand-in/close: closing the last window does not move the user, got \(wm.currentWorkspace.name)")
        expect(offScreen(folder) && offScreen(other), "stand-in/close: Finder's windows stay off screen")
        expect(sim.activePid == folder.pid, "stand-in/close: Finder is frontmost")

        let fresh = sim.addWindow(title: "Downloads", appName: "Finder",
                                  frame: CGRect(x: 0, y: 40, width: 500, height: 500), ownPid: folder.pid)
        wm.manage(window: fresh, focusIt: true)
        _ = pump()
        expect(!sim.windows[fresh]!.hidden && sim.windows[fresh]!.frame.origin != corner,
               "stand-in/new window: Finder's new window is on screen")
        expect(offScreen(folder) && offScreen(other), "stand-in/new window: the ws 2 windows stay off screen")
        wm.handle(.workspace(.named("2")))
        _ = pump()
        expect(!sim.windows[folder]!.hidden && sim.windows[folder]!.frame.origin != corner,
               "stand-in/new window: ws 2 shows its Finder windows again")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: a, focusIt: true)
        _ = pump()
        sim.asyncHides = true
        wm.handle(.workspace(.named("2")))
        _ = pump()
        wm.handle(.workspace(.named("1")))
        _ = pump()
        sim.asyncHides = false
        sim.settleRequests(includingDeferredHides: true)
        expect(sim.isAppHidden(pid: a.pid), "race staged: app ends up hidden")
        expect(wm.currentWorkspace.name == "1", "shoji believes workspace 1 is showing")
        wm.sweep()
        _ = pump()
        expect(!sim.isAppHidden(pid: a.pid),
               "sweep unhides an app buried by the hide/unhide race")
        expect(wm.sweepRepairsForTests["buried app unhidden"] == 1,
               "the sweep counts the buried app, got \(wm.sweepRepairsForTests)")
    }
}

private func testAppSwitcher() {
    // On a cmd-tab to a hidden app, the activation arrives while
    // `isAppHidden` still returns true.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: a, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: b, focusIt: true)
        _ = pump()
        expect(sim.isAppHidden(pid: a.pid), "cmd-tab-to-hidden: staged; a is hidden")

        sim.cmdTabToHidden(a)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "cmd-tab to a hidden app switches to its workspace, got ws \(wm.currentWorkspace.name)")
        expect(!sim.isAppHidden(pid: a.pid),
               "cmd-tab-to-hidden: the app ends up unhidden")
        expect(sim.windows[a]!.frame.origin != wm.parkPointForTests,
               "cmd-tab-to-hidden: restored in place, never parked")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: a, focusIt: true)
        _ = pump()
        sim.asyncHides = true
        wm.handle(.workspace(.named("2")))
        sim.userActivates(a)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "cmd-tab during our in-flight hide is honored, got ws \(wm.currentWorkspace.name)")
        sim.asyncHides = false
        sim.settleRequests(includingDeferredHides: true)
        wm.sweep()
        _ = pump()
        expect(!sim.isAppHidden(pid: a.pid),
               "cmd-tab mid-hide: the stale hide is healed, app visible")
    }

    // An app that refuses to hide becomes frontmost without the user too, so
    // shoji only follows it after the tap reports a cmd-tab. Here
    // `userActivates` without `appSwitcher` is an activation nobody chose.
    do {
        let (sim, wm, pump) = makeSim()
        let a1 = sim.addWindow(title: "a1", appName: "AppA",
                               frame: CGRect(x: 0, y: 40, width: 700, height: 500))
        wm.manage(window: a1, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("3")))
        _ = pump()
        let steam = sim.addWindow(title: "Steam", appName: "Steam",
                                  frame: CGRect(x: 200, y: 100, width: 900, height: 600),
                                  refusesHide: true)
        wm.manage(window: steam, focusIt: true)
        _ = pump()
        let corner = wm.parkPointForTests
        /// Go to ws 1, then sweep to clear the `expectedFallout` entries the
        /// trip leaves.
        func home() {
            wm.handle(.workspace(.named("1")))
            _ = pump()
            wm.sweep()
            _ = pump()
        }
        func here() -> String { wm.currentWorkspace.name }

        home()
        expect(here() == "1" && sim.windows[steam]!.frame.origin == corner,
               "app switch: staged on ws1 with the refuser parked")
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "1", "app switch: a refuser that takes the frontmost slot is still not followed")
        wm.sweep()
        _ = pump()

        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "3", "cmd-tab to an app that refuses to hide switches to its workspace, got ws \(here())")
        expect(sim.frontmostPid() == steam.pid, "app switch: the selected app stays frontmost")
        expect(sim.windows[steam]!.frame.origin != corner, "app switch: its window is back in place")
        expect(!wm.hasPendingAppSwitchForTests, "app switch: the answer consumed it")

        home()
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "1", "a consumed app switch does not cover the refuser's next activation")
        wm.sweep()
        _ = pump()

        wm.appSwitcher(.opened)
        wm.appSwitcher(.cancelled)
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "1", "a cancelled app switch covers no activation")
        wm.sweep()
        _ = pump()

        // If the user selects the app already in front, macOS activates
        // nothing, so no event ends the switch.
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        wm.sweep()
        _ = pump()
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "3", "the answer to an app switch may arrive after a sweep, got ws \(here())")
        home()
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        wm.sweep()
        wm.sweep()
        _ = pump()
        expect(!wm.hasPendingAppSwitchForTests, "an app switch never answered is retired by its second sweep")
        expect(wm.sweepRepairsForTests["app switch not answered"] == 1,
               "the sweep counts the app switch that got no answer, got \(wm.sweepRepairsForTests)")
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "1", "a retired app switch does not cover a later promotion")
        wm.sweep()
        _ = pump()

        // A click on an icon in the switcher selects an app while cmd is
        // still held.
        wm.appSwitcher(.opened)
        wm.sweep()
        wm.sweep()
        _ = pump()
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "3", "shoji follows an app selected while the switcher is open, got ws \(here())")
        wm.appSwitcher(.committed)
        expect(!wm.hasPendingAppSwitchForTests, "releasing cmd after the answer arms nothing")

        home()
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        wm.handle(.workspace(.named("2")))
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "2", "a command retires an unanswered app switch, got ws \(here())")

        // Steam is two processes. The switcher activates the one with no window
        // shoji manages, and that one activates the helper that owns the windows.
        let shell = sim.addWindow(title: "", appName: "SteamShell",
                                  frame: CGRect(x: -15000, y: 15955, width: 1, height: 1))
        home()
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.userActivates(shell)
        _ = pump()
        expect(here() == "1" && wm.hasPendingAppSwitchForTests,
               "an activation that reaches no window leaves the app switch open")
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "3", "the app behind it answers the switch, got ws \(here())")

        home()
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.refocusWithoutActivating(steam)
        _ = pump()
        expect(here() == "1" && wm.hasPendingAppSwitchForTests,
               "an app that is not frontmost does not answer the app switch")
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "3", "...and shoji still follows the selected app, got ws \(here())")

        // macOS reports the selected app's activation while
        // `frontmostApplication` still returns the previous app, and Steam posts
        // no later event.
        home()
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.cmdTabAnnouncedFirst(steam)
        _ = pump()
        expect(here() == "3",
               "shoji follows an activation reported before the frontmost read changes, got ws \(here())")
        expect(sim.frontmostPid() == steam.pid && sim.windows[steam]!.frame.origin != corner,
               "...and ends up frontmost and in place")

        wm.handle(.workspace(.named("2")))
        _ = pump()
        wm.handle(.workspace(.named("1")))
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "3", "the selected app overrides shoji's unanswered focus request, got ws \(here())")

        // shoji drops focus events after a wake, and the activation of the
        // selected app can be among them.
        home()
        var clock = Date()
        wm.now = { clock }
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        wm.systemDidWake("test wake")
        clock = clock.addingTimeInterval(wm.wakeSettleDurationForTests + 0.2)
        _ = pump()
        sim.userActivates(steam)
        _ = pump()
        expect(here() == "1", "an app switch does not survive wake, got ws \(here())")
    }

    // An activation of the app in front when the switcher opened doesn't
    // answer the switch.
    do {
        let (sim, wm, pump) = makeSim()
        let a2 = sim.addWindow(title: "a2", appName: "A",
                               frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: a2, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        let a1 = sim.addWindow(title: "a1", appName: "A",
                               frame: CGRect(x: 0, y: 40, width: 800, height: 500), ownPid: a2.pid)
        let c = sim.addWindow(title: "c", appName: "C",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: c, focusIt: true)
        wm.manage(window: a1, focusIt: true)
        _ = pump()
        wm.sweep()
        _ = pump()
        expect(wm.currentWorkspace.name == "2" && sim.frontmostPid() == a1.pid,
               "origin announcement: staged on ws2 with A frontmost")
        sim.resetCounters()
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.userActivates(a2)
        sim.userActivates(c)
        _ = pump()
        expect(wm.currentWorkspace.name == "2" && wm.currentWorkspace.focusedWindow?.window == c,
               "shoji records focus on the selected app, on its workspace, got ws \(wm.currentWorkspace.name)")
        // Following A's activation would also end on ws 2, so only the hide
        // count shows it.
        expect(sim.hideAppCalls == 0,
               "a stale activation of the app the switch started from is not followed: no app was hidden, got \(sim.hideAppCalls)")
    }

    // An app that shoji hid still reads hidden and isn't frontmost when its
    // early activation arrives.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: a, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: b, focusIt: true)
        _ = pump()
        wm.sweep()
        _ = pump()
        expect(sim.isAppHidden(pid: a.pid) && sim.frontmostPid() == b.pid,
               "early announcement: staged with a hidden and b frontmost")
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.cmdTabAnnouncedFirst(a)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "cmd-tab to a hidden app is followed on its first event, got ws \(wm.currentWorkspace.name)")
        expect(!sim.isAppHidden(pid: a.pid) && sim.frontmostPid() == a.pid,
               "...and the app ends up on screen and frontmost")
    }

    // A late hide of B takes effect while the switcher is open, so no app is
    // frontmost when the user picks A.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: a, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: b, focusIt: true)
        _ = pump()
        wm.sweep()
        _ = pump()
        wm.appSwitcher(.opened)
        sim.hideApp(pid: b.pid)
        wm.appSwitcher(.committed)
        sim.cmdTabToHidden(a)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "shoji follows the selected app after a stale hide hid the previous window, got ws \(wm.currentWorkspace.name)")
        expect(!sim.isAppHidden(pid: a.pid), "...and the selected app is on screen")
    }

    // shoji ignores Finder's events on an empty workspace, except after a
    // cmd-tab to Finder.
    do {
        let (sim, wm, pump) = makeSim()
        let folder = sim.addWindow(title: "static", appName: "Finder",
                                   frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        sim.finderPid = folder.pid
        wm.manage(window: folder, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("3")))
        _ = pump()
        let steam = sim.addWindow(title: "Steam", appName: "Steam",
                                  frame: CGRect(x: 200, y: 100, width: 900, height: 600),
                                  refusesHide: true)
        wm.manage(window: steam, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        wm.sweep()
        _ = pump()
        sim.userActivates(steam)
        _ = pump()
        expect(wm.currentWorkspace.name == "2" && sim.frontmostPid() == steam.pid,
               "stand-in pick: staged on an empty ws2 with the refuser frontmost")
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.userActivates(folder)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "cmd-tab to the stand-in goes to its own window, got ws \(wm.currentWorkspace.name)")
        expect(sim.windows[folder]!.frame.origin != wm.parkPointForTests && !sim.windows[folder]!.hidden,
               "...which is back in place")
    }

    // Steam is frontmost when the switcher opens, then focuses its other window, on ws 4.
    do {
        let (sim, wm, pump) = makeSim()
        let a1 = sim.addWindow(title: "a1", appName: "AppA",
                               frame: CGRect(x: 0, y: 40, width: 700, height: 500))
        wm.manage(window: a1, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("4")))
        _ = pump()
        let s2 = sim.addWindow(title: "Friends", appName: "Steam",
                               frame: CGRect(x: 200, y: 100, width: 400, height: 600),
                               refusesHide: true)
        wm.manage(window: s2, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("3")))
        _ = pump()
        let s1 = sim.addWindow(title: "Steam", appName: "Steam",
                               frame: CGRect(x: 200, y: 100, width: 900, height: 600),
                               ownPid: s2.pid, refusesHide: true)
        wm.manage(window: s1, focusIt: true)
        _ = pump()
        wm.sweep()
        _ = pump()
        expect(wm.currentWorkspace.name == "3" && sim.frontmostPid() == s1.pid,
               "switch origin: staged on ws3 with the refuser frontmost")

        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.refocusWithoutActivating(s2)
        _ = pump()
        expect(wm.currentWorkspace.name == "3",
               "the app the switch started from cannot answer it, got ws \(wm.currentWorkspace.name)")
        expect(wm.hasPendingAppSwitchForTests, "...and does not consume it")
        sim.cmdTabToHidden(a1)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "shoji still follows the selected app, got ws \(wm.currentWorkspace.name)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let browser = sim.addWindow(title: "browser", appName: "Browser", frame: frame)
        wm.manage(window: browser, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("4"))); _ = pump()
        let steam = sim.addWindow(title: "steam", appName: "Steam", frame: frame, refusesHide: true)
        wm.manage(window: steam, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("3"))); _ = pump()
        let game = sim.addWindow(title: "game", appName: "Game", frame: frame)
        wm.manage(window: game, focusIt: true); _ = pump()
        expect(sim.frontmostPid() == game.pid && sim.isAppHidden(pid: browser.pid)
                && sim.windows[steam]!.frame.origin == wm.parkPointForTests,
               "hold: staged; the game is frontmost, the browser is hidden, Steam is parked")

        let gameHome = sim.windows[game]!.frame
        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        expect(!sim.isAppHidden(pid: game.pid),
               "hold: shoji does not hide the frontmost app before the OS answers the focus request")
        expect(sim.windows[game]!.frame.origin == wm.parkPointForTests,
               "hold: the window of the frontmost app goes to the corner immediately")
        _ = pump()
        expect(sim.promotions == 0,
               "hold: a switch does not let the OS select the frontmost app, got \(sim.promotions) promotion(s)")
        expect(sim.frontmostPid() == browser.pid, "hold: the browser is frontmost after the switch")
        expect(sim.isAppHidden(pid: game.pid), "hold: the game hides after the browser is frontmost")
        expect(sim.focusCalls == 1, "hold: one focus request is sufficient, got \(sim.focusCalls)")
        expect(sim.windows[game]!.frame == gameHome && wm.temporarilyParkedForTests.isEmpty,
               "hold: the window is in its position again when the game is hidden,"
               + " got \(sim.windows[game]!.frame)")
        expect(sim.visibleExits == 1 && sim.visibleMoves == 1 && sim.setFrameCalls == 0,
               "hold: the only move in view takes the window of the game off screen,"
               + " got \(sim.visibleMoves) move(s), \(sim.visibleExits) exit(s)")

        let browserHome = sim.windows[browser]!.frame
        sim.resetCounters()
        wm.handle(.workspace(.named("3"))); _ = pump()
        expect(sim.promotions == 0 && sim.frontmostPid() == game.pid && sim.isAppHidden(pid: browser.pid),
               "hold: the return switch has the same result")
        expect(sim.windows[game]!.frame == gameHome && sim.windows[browser]!.frame == browserHome
                && sim.visibleMoves == sim.visibleExits,
               "hold: the return switch does not move a window in view")

        // A second switch before the first focus request completes. A hide of
        // the game sent here would take effect after its activation.
        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        wm.handle(.workspace(.named("3")))
        _ = pump()
        expect(sim.promotions == 0,
               "hold: two fast switches cause no promotion, got \(sim.promotions)")
        expect(wm.currentWorkspace.name == "3" && sim.frontmostPid() == game.pid,
               "hold: two fast switches end on the last workspace with its app frontmost")
        expect(!sim.isAppHidden(pid: game.pid) && sim.isAppHidden(pid: browser.pid),
               "hold: after two fast switches, only the app of the other workspace is hidden")
        expect(sim.windows[game]!.frame == gameHome && sim.windows[browser]!.frame == browserHome
                && wm.temporarilyParkedForTests.isEmpty,
               "hold: after two fast switches, each window is in its position")

        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        sim.refocusWithoutActivating(game)
        _ = pump()
        expect(wm.currentWorkspace.name == "1" && sim.focusCalls == 1,
               "hold: an event from the held app causes no workspace change and no second"
               + " focus request, got ws \(wm.currentWorkspace.name), \(sim.focusCalls) request(s)")

        // Steam, parked, takes the focus again each time shoji takes it back.
        sim.userActivates(steam); _ = pump()
        sim.userActivates(steam); _ = pump()
        expect(sim.frontmostPid() == steam.pid, "parked refuser: staged; Steam is frontmost and parked")
        sim.resetCounters()
        wm.appSwitcher(.opened)
        wm.sweep(); _ = pump()
        expect(sim.focusCalls == 0, "parked refuser: shoji does not take the focus during an app switch")
        wm.appSwitcher(.cancelled)
        wm.sweep(); _ = pump()
        expect(sim.frontmostPid() == browser.pid && sim.focusCalls == 1,
               "parked refuser: the sweep gives the focus back to the window of this workspace")
        expect(wm.sweepRepairsForTests["focus taken back from a parked app"] == 1,
               "parked refuser: the sweep counts it one time, got \(wm.sweepRepairsForTests)")
        expect(wm.currentWorkspace.name == "1", "parked refuser: the sweep does not change workspace")

        wm.handle(.workspace(.named("4"))); _ = pump()
        sim.resetCounters()
        wm.sweep(); _ = pump()
        expect(sim.focusCalls == 0 && sim.frontmostPid() == steam.pid,
               "parked refuser: the sweep leaves a refuser that is on the visible workspace")
    }
}

private func testParkingUntilHidden() {
    // The user returns after the app hid and before shoji confirms the hide.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        let home = sim.windows[b]!.frame

        wm.handle(.workspace(.named("1")))
        sim.settleRequests()
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        expect(sim.isAppHidden(pid: b.pid) && wm.temporarilyParkedForTests == [b],
               "held park, fast return: staged; B is hidden with its window in the corner")
        sim.resetCounters()
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(!sim.isAppHidden(pid: b.pid) && sim.windows[b]!.frame == home,
               "held park, fast return: B is on screen in its position, got \(sim.windows[b]!.frame)")
        expect(sim.visibleMoves == sim.visibleExits,
               "held park, fast return: shoji did not move a window in view, got \(sim.visibleMoves) move(s),"
               + " \(sim.visibleExits) exit(s)")
    }

    // The frontmost app refuses to hide, and its window is floating, so `park`
    // moves its position from `temporarilyParked` to `stashedFrame`.
    do {
        let (sim, wm, pump) = makeSim()
        let f = sim.addWindow(title: "f", appName: "F",
                              frame: CGRect(x: 200, y: 100, width: 500, height: 400), refusesHide: true)
        wm.manage(window: f, focusIt: true); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        let home = sim.windows[f]!.frame
        wm.handle(.workspace(.named("2")))
        expect(wm.temporarilyParkedForTests == [f],
               "held park, refuser: staged; the window is in the corner for the held hide")
        _ = pump()
        expect(!sim.isAppHidden(pid: f.pid) && sim.windows[f]!.frame.origin == wm.parkPointForTests
                && wm.temporarilyParkedForTests.isEmpty,
               "held park, refuser: the window of an app that refuses to hide stays in the corner")
        wm.handle(.workspace(.named("1"))); _ = pump()
        expect(sim.windows[f]!.frame == home,
               "held park, refuser: the window returns to its position, got \(sim.windows[f]!.frame)")
    }

    // The user unminimizes a window of an app in `heldHides`.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let a1 = sim.addWindow(title: "a1", appName: "A", frame: frame)
        let a2 = sim.addWindow(title: "a2", appName: "A", frame: frame, ownPid: a1.pid)
        for w in [a1, a2] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        sim.minimize(a2); _ = pump()
        let homes = [a1, a2].map { sim.windows[$0]!.frame }

        wm.handle(.workspace(.named("1")))
        expect(wm.temporarilyParkedForTests == [a1],
               "held park, unminimize: staged; the minimized window is not in the corner")
        sim.unminimize(a2)
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        expect(sim.windows[a2]!.frame.origin == wm.parkPointForTests,
               "held park, unminimize: the window goes to the corner, got \(sim.windows[a2]!.frame)")
        _ = pump()
        expect(sim.isAppHidden(pid: a1.pid) && [a1, a2].map { sim.windows[$0]!.frame } == homes,
               "held park, unminimize: the app hides with its windows in position")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let a1 = sim.addWindow(title: "a1", appName: "A", frame: frame)
        let a2 = sim.addWindow(title: "a2", appName: "A", frame: frame, ownPid: a1.pid)
        for w in [a1, a2] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        let homes = [a1, a2].map { sim.windows[$0]!.frame }

        sim.unresponsivePids = [a1.pid]
        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        expect(sim.timeouts == 1 && sim.setPositionCalls == 0,
               "held park, busy app: shoji asks one time and moves nothing, got \(sim.timeouts) timeout(s),"
               + " \(sim.setPositionCalls) move(s)")
        sim.unresponsivePids = []
        _ = pump()
        expect(sim.isAppHidden(pid: a1.pid) && [a1, a2].map { sim.windows[$0]!.frame } == homes,
               "held park, busy app: the app hides with its windows in position")
    }

    // shoji moves each window of the old workspace to the corner before its
    // app hides. Z has the focus, X is the tab in front, and Y is behind X.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let other = sim.addWindow(title: "other", appName: "Other", frame: frame)
        wm.manage(window: other, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let z = sim.addWindow(title: "z", appName: "Z", frame: frame)
        let x = sim.addWindow(title: "x", appName: "X", frame: frame)
        let y = sim.addWindow(title: "y", appName: "Y", frame: frame)
        wm.manage(window: z, focusIt: true); _ = pump()
        wm.manage(window: x, focusIt: true); _ = pump()
        wm.handle(.split(.horizontal)); wm.handle(.layout(.tabbed)); _ = pump()
        wm.manage(window: y, focusIt: true); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        expect(sim.frontmostPid() == z.pid && sim.windows[x]!.frame == sim.windows[y]!.frame
                && sim.windows[x]!.frame != sim.windows[z]!.frame,
               "leave: staged; Z has the focus, and X and Y are tabs of one container\n\(wm.debugSnapshot())")
        let homes = [x, y, z].map { sim.windows[$0]!.frame }

        sim.asyncHides = true
        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        expect([x, y, z].allSatisfy { !sim.windows[$0]!.hidden
                    && sim.windows[$0]!.frame.origin == wm.parkPointForTests },
               "leave: each window is in the corner before its app is hidden")
        expect(sim.positionWrites == [y, x, z],
               "leave: the windows go from back to front, got \(sim.positionWrites.map { sim.windows[$0]!.title })")
        expect(sim.visibleExits == 3 && sim.visibleMoves == 3,
               "leave: each move takes a window off screen, got \(sim.visibleMoves) move(s),"
               + " \(sim.visibleExits) exit(s)")
        sim.settleRequests(includingDeferredHides: true)
        sim.asyncHides = false
        _ = pump()
        expect([x, y, z].allSatisfy { sim.windows[$0]!.hidden }
                && [x, y, z].map { sim.windows[$0]!.frame } == homes
                && wm.temporarilyParkedForTests.isEmpty,
               "leave: each app is hidden with its window in position")
        expect(sim.visibleMoves == 3, "leave: shoji puts the windows back unseen, got \(sim.visibleMoves) move(s)")
    }

    // Only X posts an event after its hide, so shoji restores X's window and
    // leaves Y's and Z's in the corner.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let other = sim.addWindow(title: "other", appName: "Other", frame: frame)
        wm.manage(window: other, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let x = sim.addWindow(title: "x", appName: "X", frame: frame)
        let y = sim.addWindow(title: "y", appName: "Y", frame: frame)
        let z = sim.addWindow(title: "z", appName: "Z", frame: frame)
        for w in [x, y, z] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        let homes = [x, y, z].map { sim.windows[$0]!.frame }

        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        deliverActivation(sim, wm)
        sim.refocusWithoutActivating(x)
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        expect(sim.isAppHidden(pid: x.pid) && sim.windows[x]!.frame == homes[0],
               "leave, one hide complete: the window of the hidden app is in its position")
        expect(wm.temporarilyParkedForTests == [y, z]
                && sim.visibleMoves == sim.visibleExits,
               "leave, one hide complete: the windows of the other apps stay in the corner,"
               + " got \(sim.visibleMoves) move(s), \(sim.visibleExits) exit(s)")
        _ = pump()
        expect([x, y, z].map { sim.windows[$0]!.frame } == homes && wm.temporarilyParkedForTests.isEmpty,
               "leave, one hide complete: each window is in its position at the end")
    }

    // A hidden app opens a window, and the user switches before shoji unhides
    // the app.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let h1 = sim.addWindow(title: "h1", appName: "H", frame: frame)
        wm.manage(window: h1, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let other = sim.addWindow(title: "other", appName: "Other", frame: frame)
        wm.manage(window: other, focusIt: true); _ = pump()
        expect(sim.isAppHidden(pid: h1.pid), "leave, hidden app: staged; H is hidden")
        let h2 = sim.addWindow(title: "h2", appName: "H", frame: frame, ownPid: h1.pid)
        wm.manage(window: h2, focusIt: false)
        wm.handle(.workspace(.named("3")))
        expect(!wm.temporarilyParkedForTests.contains(h2),
               "leave, hidden app: shoji does not move a window that no hide follows")
        _ = pump()
    }

    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let other = sim.addWindow(title: "other", appName: "Other", frame: frame)
        wm.manage(window: other, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let a1 = sim.addWindow(title: "a1", appName: "A", frame: frame)
        let a2 = sim.addWindow(title: "a2", appName: "A", frame: frame, ownPid: a1.pid)
        let c = sim.addWindow(title: "c", appName: "C", frame: frame)
        for w in [a1, a2, c] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        let homes = [a1, a2, c].map { sim.windows[$0]!.frame }

        sim.unresponsivePids = [a1.pid]
        sim.resetCounters()
        wm.handle(.workspace(.named("1")))
        expect(sim.timeouts == 1 && sim.positionWrites == [c],
               "leave, busy app: shoji asks the busy app one time and moves the other window,"
               + " got \(sim.timeouts) timeout(s), \(sim.positionWrites.count) move(s)")
        sim.unresponsivePids = []
        _ = pump()
        expect([a1, a2, c].allSatisfy { sim.windows[$0]!.hidden }
                && [a1, a2, c].map { sim.windows[$0]!.frame } == homes,
               "leave, busy app: each app hides with its windows in position")
    }
}

private func testHeldHides() {
    // After a wake, the frontmost app can have its windows on another
    // workspace while the current one is empty.
    do {
        let (sim, wm, pump) = makeSim()
        var clock = Date()
        wm.now = { clock }
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        wm.systemDidWake("test wake")
        sim.userActivates(a)
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        expect(wm.currentWorkspace.name == "2" && sim.frontmostPid() == a.pid,
               "hold after wake: staged; the app of workspace 1 is frontmost on workspace 2")
        sim.resetCounters()
        clock = clock.addingTimeInterval(wm.wakeSettleDurationForTests + 0.2)
        _ = pump()
        expect(sim.promotions == 0, "hold after wake: no promotion, got \(sim.promotions)")
        expect(sim.isAppHidden(pid: a.pid), "hold after wake: the app is hidden")
        expect(sim.activateFallbackCalls == 1,
               "hold after wake: shoji asked for the focus of the empty workspace one time,"
               + " got \(sim.activateFallbackCalls)")
    }

    // A is frontmost when the user leaves workspace 1, so its hide waits, and
    // then A opens a window on workspace 2.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let a1 = sim.addWindow(title: "a1", appName: "A", frame: frame)
        wm.manage(window: a1, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2")))
        let a2 = sim.addWindow(title: "a2", appName: "A", frame: frame, ownPid: a1.pid)
        wm.manage(window: a2, focusIt: true)
        _ = pump()
        expect(wm.currentWorkspace.name == "2" && !sim.isAppHidden(pid: a1.pid),
               "hold dropped: the app stays visible on the workspace of its new window")
        expect(sim.windows[a1]!.frame.origin == wm.parkPointForTests,
               "hold dropped: the window on the old workspace is parked")
        expect(sim.windows[a2]!.frame.origin != wm.parkPointForTests,
               "hold dropped: the new window is on screen")
    }

    // macOS posts the cmd-tab's activation before `frontmostPid()` changes and
    // posts no other event, so shoji can't wait for one to hide the old app.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.asyncHides = true
        sim.resetCounters()
        sim.cmdTabAnnouncedFirst(a)
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        expect(wm.currentWorkspace.name == "1" && sim.frontmostPid() == b.pid,
               "hold and report: staged; shoji followed, and the frontmost read is old")
        expect(sim.hideAppCalls == 0,
               "hold and report: shoji doesn't hide the old app before the new one is on screen,"
               + " got \(sim.hideAppCalls) request(s)")
        heldHidesMustSettle = false
        defer { heldHidesMustSettle = true }
        _ = pump()
        expect(sim.hideAppCalls == 1, "hold and report: then it does, got \(sim.hideAppCalls) request(s)")
        sim.asyncHides = false
        sim.settleRequests(includingDeferredHides: true)
        _ = pump()
        expect(sim.isAppHidden(pid: b.pid) && sim.promotions == 0 && wm.heldHidePidsForTests.isEmpty,
               "hold and report: the old app is hidden, with no promotion")
    }

    // Finder is in `heldHides` when the user goes on to an empty workspace,
    // where shoji activates Finder.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let finder = sim.addWindow(title: "finder", appName: "Finder", frame: frame)
        sim.finderPid = finder.pid
        wm.manage(window: finder, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()
        expect(sim.frontmostPid() == finder.pid, "stand-in hold: staged; Finder is frontmost on workspace 1")

        sim.resetCounters()
        wm.handle(.workspace(.named("2")))
        wm.handle(.workspace(.named("3")))
        _ = pump()
        expect(wm.currentWorkspace.name == "3" && sim.frontmostPid() == finder.pid,
               "stand-in hold: Finder is frontmost on the empty workspace")
        expect(sim.promotions == 0, "stand-in hold: no promotion, got \(sim.promotions)")
        expect(sim.isAppHidden(pid: b.pid) && !sim.isAppHidden(pid: finder.pid),
               "stand-in hold: the other app is hidden, and Finder is not")
    }

    // The user closes Finder's last managed window while Finder is frontmost
    // on an empty workspace.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let finder = sim.addWindow(title: "finder", appName: "Finder", frame: frame)
        let keeper = sim.addWindow(title: "desktop", appName: "Finder", frame: frame, ownPid: finder.pid)
        sim.finderPid = finder.pid
        wm.manage(window: finder, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("3"))); _ = pump()
        sim.close(finder); _ = pump()
        _ = keeper

        heldHidesMustSettle = false
        sim.ignoresActivation = [b.pid]
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(wm.heldHidePidsForTests.isEmpty,
               "no managed window: shoji holds no hide, got \(wm.heldHidePidsForTests.sorted())")
        heldHidesMustSettle = true
        sim.ignoresActivation = []
    }

    // The user selects a hidden app whose focused window can't be read, and a
    // sweep runs before shoji reads again. The app then looks like one that
    // unhid itself.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()

        sim.unresponsivePids = [a.pid]
        sim.unhideApp(pid: a.pid)
        sim.userActivates(a)
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        sim.resetCounters()
        wm.sweep()
        expect(sim.setPositionCalls == 0,
               "slow follow: the sweep does not park the app that the user selected")
        expect(sim.focusCalls == 0,
               "slow follow: the sweep does not take the focus from the app that the user selected")
        sim.unresponsivePids = []
        _ = pump()
        expect(wm.currentWorkspace.name == "1" && sim.frontmostPid() == a.pid,
               "slow follow: shoji follows when the app answers, got ws \(wm.currentWorkspace.name)")
        expect(sim.promotions == 0, "slow follow: no promotion, got \(sim.promotions)")
    }

    // A display is disconnected while the app with the window on that display
    // is frontmost, and the other display shows an empty workspace.
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.moveToOutput(.direction(.right))); _ = pump()
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        expect(sim.frontmostPid() == a.pid && wm.focusedOutputForTests.name == "Side",
               "hold on disconnect: staged; the app is frontmost on the side display")
        sim.resetCounters()
        wm.screens = { [mainScreen] }
        wm.screensChanged(); _ = pump()
        expect(sim.isAppHidden(pid: a.pid), "hold on disconnect: the app is hidden")
        expect(sim.promotions == 0, "hold on disconnect: no promotion, got \(sim.promotions)")
        expect(sim.activateFallbackCalls == 1,
               "hold on disconnect: shoji asked for the focus of the empty workspace one time,"
               + " got \(sim.activateFallbackCalls)")
    }

    // A keeps a panel that shoji doesn't manage, so the app still has a window
    // after a closes.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        let other = sim.addWindow(title: "panel", appName: "A", frame: frame, ownPid: a.pid, popup: true)
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()
        _ = other

        sim.resetCounters()
        wm.handle(.workspace(.named("2")))
        sim.close(a)
        _ = pump()
        expect(sim.hideAppCalls == 0,
               "hold, window closed: shoji does not hide an app without a managed window,"
               + " got \(sim.hideAppCalls) request(s)")
        expect(wm.currentWorkspace.name == "2" && sim.frontmostPid() == b.pid,
               "hold, window closed: the switch is complete")
    }

    // An app in `heldHides` quits, and its pid can later belong to another process.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()

        heldHidesMustSettle = false
        sim.ignoresActivation = [b.pid]
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(wm.heldHidePidsForTests == [a.pid], "hold, app quit: staged; the hide of A is held")
        sim.vanish(a)
        wm.appTerminated(a.pid)
        expect(wm.heldHidePidsForTests.isEmpty, "hold, app quit: the hold is gone")
        heldHidesMustSettle = true
        sim.ignoresActivation = []
        _ = pump()
    }

    // The OS doesn't complete shoji's focus request for X, and the user cmd-tabs
    // to Z. A request left pending would keep X in `heldHides`.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        let x1 = sim.addWindow(title: "x1", appName: "X", frame: frame)
        wm.manage(window: a, focusIt: true); wm.manage(window: x1, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let x2 = sim.addWindow(title: "x2", appName: "X", frame: frame, ownPid: x1.pid)
        let y = sim.addWindow(title: "y", appName: "Y", frame: frame)
        let z = sim.addWindow(title: "z", appName: "Z", frame: frame)
        for w in [x2, y, z] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        expect(sim.frontmostPid() == y.pid, "stale request: staged; Y is frontmost")
        sim.ignoresActivation = [x1.pid]
        wm.handle(.focus(.left))
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.userActivates(z)
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == z,
               "stale request: staged; the window that the user selected has the focus")
        sim.close(x2)
        _ = pump()
        expect(sim.isAppHidden(pid: x1.pid), "stale request: shoji hides the app that left the workspace")
        sim.ignoresActivation = []
    }

    // A late hide hides Finder on an empty workspace, and macOS makes B,
    // which unhid itself, frontmost.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let finder = sim.addWindow(title: "finder", appName: "Finder", frame: frame)
        sim.finderPid = finder.pid
        wm.manage(window: finder, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("3"))); _ = pump()
        expect(sim.frontmostPid() == finder.pid && sim.isAppHidden(pid: b.pid),
               "buried stand-in: staged; Finder stands in on the empty workspace 3")
        sim.unhideApp(pid: b.pid)
        sim.asyncHides = true
        sim.hideApp(pid: finder.pid)
        sim.asyncHides = false
        sim.settleRequests(includingDeferredHides: true)
        expect(sim.frontmostPid() == b.pid, "buried stand-in: staged; the OS made B frontmost")
        _ = pump()
        expect(wm.currentWorkspace.name == "3",
               "buried stand-in: shoji does not follow the app that the OS made frontmost,"
               + " got ws \(wm.currentWorkspace.name)")
        expect(sim.frontmostPid() == finder.pid && !sim.isAppHidden(pid: finder.pid),
               "buried stand-in: Finder is visible and frontmost again")

        wm.sweep(); _ = pump()
        expect(wm.sweepRepairsForTests["escaped app parked"] == 1,
               "buried stand-in: the sweep counts the app that escaped, got \(wm.sweepRepairsForTests)")
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        sim.asyncHides = true
        sim.hideApp(pid: finder.pid)
        sim.asyncHides = false
        sim.settleRequests(includingDeferredHides: true)
        sim.userActivates(b)
        _ = pump()
        expect(wm.currentWorkspace.name == "2" && sim.frontmostPid() == b.pid,
               "buried stand-in: shoji follows the app that the user selected, got ws \(wm.currentWorkspace.name)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()

        heldHidesMustSettle = false
        sim.ignoresActivation = [b.pid]
        sim.resetCounters()
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(!sim.isAppHidden(pid: a.pid) && sim.frontmostPid() == a.pid,
               "no answer: the old app stays while it is frontmost")
        wm.sweep(); _ = pump()
        expect(!sim.isAppHidden(pid: a.pid) && sim.focusCalls == 2,
               "no answer: the first sweep asks for the focus again, got \(sim.focusCalls) request(s)")
        expect(wm.sweepRepairsForTests["focus asked again for a held hide"] == 1
                   && wm.sweepRepairsForTests["held hide forced"] == nil,
               "no answer: the first sweep counts one more focus request, got \(wm.sweepRepairsForTests)")
        wm.sweep(); _ = pump()
        expect(sim.isAppHidden(pid: a.pid), "no answer: the second sweep hides the old app")
        expect(wm.sweepRepairsForTests["held hide forced"] == 1,
               "no answer: the second sweep counts one forced hide, got \(wm.sweepRepairsForTests)")
        heldHidesMustSettle = true
        sim.ignoresActivation = []
    }
}

private func testBackgroundApps() {
    // An app focuses its other window when shoji parks its focused one.
    do {
        let (sim, wm, pump) = makeSim()
        let a1 = sim.addWindow(title: "a1", appName: "AppX",
                               frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        let b1 = sim.addWindow(title: "b1", appName: "AppY",
                               frame: CGRect(x: 500, y: 40, width: 500, height: 500))
        wm.manage(window: a1, focusIt: true)
        wm.manage(window: b1, focusIt: true)
        _ = pump()
        wm.handle(.workspace(.named("2")))
        _ = pump()
        let x2 = sim.addWindow(title: "x2", appName: "AppX",
                               frame: CGRect(x: 100, y: 80, width: 600, height: 500),
                               ownPid: a1.pid)
        wm.manage(window: x2, focusIt: true)
        _ = pump()
        wm.now = { Date().addingTimeInterval(10) }
        wm.handle(.moveToWorkspace(.named("3")))
        _ = pump()
        sim.refocusWithoutActivating(a1)
        _ = pump()
        expect(wm.currentWorkspace.name == "2",
               "same-app focus fallout after a move must not switch workspaces, got \(wm.currentWorkspace.name)")

        sim.unhideApp(pid: a1.pid)
        sim.userActivates(a1)
        _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "a real activation is never eaten by a stale fallout token, got \(wm.currentWorkspace.name)")
    }

    // Xcode comes to the front while it launches, before shoji can read its
    // windows, so shoji drops the activation and macOS doesn't send another.
    do {
        let (sim, wm, pump) = makeSim { $0.defaultLayout = .tabbed }
        let terminal = sim.addWindow(title: "terminal", appName: "Ghostty",
                                     frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        wm.manage(window: terminal, focusIt: true); _ = pump()
        let xcode = sim.addWindow(title: "project", appName: "Xcode",
                                  frame: CGRect(x: 100, y: 80, width: 800, height: 600))
        sim.unresponsivePids = [xcode.pid]
        sim.userActivates(xcode); _ = pump()
        sim.unresponsivePids = []
        wm.managedAppPids = { [terminal.pid, xcode.pid] }
        wm.sweep(); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == xcode && sim.frontmostPid() == xcode.pid,
               "slow launch: the sweep that adopts the frontmost app's window focuses it")
        expect(wm.currentWorkspace.name == "1", "slow launch: and stays on the workspace")
    }

    // The same, but shoji can read the windows before the next sweep.
    do {
        let (sim, wm, pump) = makeSim { $0.defaultLayout = .tabbed }
        let terminal = sim.addWindow(title: "terminal", appName: "Ghostty",
                                     frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        wm.manage(window: terminal, focusIt: true); _ = pump()
        let xcode = sim.addWindow(title: "project", appName: "Xcode",
                                  frame: CGRect(x: 100, y: 80, width: 800, height: 600))
        sim.unresponsivePids = [xcode.pid]
        sim.userActivates(xcode); _ = pump()
        wm.managedAppPids = { [terminal.pid, xcode.pid] }
        wm.sweep()
        sim.unresponsivePids = []
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == xcode,
               "slow launch: the retry that adopts the frontmost app's window focuses it")
    }

    // macOS activates an app before the app answers AX calls. A read would
    // block the main thread until it does.
    do {
        let (sim, wm, pump) = makeSim { $0.defaultLayout = .tabbed }
        let terminal = sim.addWindow(title: "terminal", appName: "Ghostty",
                                     frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        wm.manage(window: terminal, focusIt: true); _ = pump()
        let editor = sim.addWindow(title: "editor", appName: "Editor",
                                   frame: CGRect(x: 100, y: 80, width: 800, height: 600))
        wm.managedAppPids = { [editor.pid] }
        sim.unresponsivePids = [editor.pid]
        sim.resetCounters()
        // Without its timers.
        wm.scheduleAfter = { _, _ in }
        sim.userActivates(editor); _ = pump()
        wm.handleAX(.appActivated(editor.pid)); _ = pump()
        expect(sim.focusedWindowCalls == 0, "launch: no read before the app answers, got \(sim.focusedWindowCalls)")
        sim.unresponsivePids = []
        _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == editor && wm.windowCountForTests == 2,
               "launch: the window is tiled and focused when the app answers")
    }

    // The user leaves an app that is still launching, and opens the switcher.
    do {
        let (sim, wm, pump) = makeSim()
        let terminal = sim.addWindow(title: "terminal", appName: "Ghostty",
                                     frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        wm.manage(window: terminal, focusIt: true); _ = pump()
        let editor = sim.addWindow(title: "editor", appName: "Editor",
                                   frame: CGRect(x: 100, y: 80, width: 800, height: 600))
        wm.managedAppPids = { [editor.pid] }
        sim.unresponsivePids = [editor.pid]
        sim.userActivates(editor); _ = pump()
        sim.userActivates(terminal); _ = pump()
        wm.appSwitcher(.opened)
        sim.unresponsivePids = []
        _ = pump()
        expect(wm.windowCountForTests == 2 && wm.currentWorkspace.focusedWindow?.window == terminal,
               "launch: an app that the user left doesn't take the focus when it answers")
        expect(wm.hasPendingAppSwitchForTests, "launch: and doesn't complete the user's cmd-tab")
    }

    // The app is busy when shoji registers for its new window's events.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.managedAppPids = { [a.pid] }
        wm.sweep(); _ = pump()
        let b = sim.addWindow(title: "b", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500),
                              ownPid: a.pid)
        sim.unresponsivePids = [a.pid]
        wm.handleAX(.windowCreated(b)); _ = pump()
        expect(sim.watched == [a], "busy app: staged; the registration for b timed out")
        sim.unresponsivePids = []
        wm.sweep(); _ = pump()
        expect(sim.watched == [a, b], "busy app: the sweep registers for the window's events again")
    }

    // The frontmost app has a window on this workspace, but its focused one is
    // parked on another. The sweep must not switch to that workspace.
    do {
        let (sim, wm, pump) = makeSim()
        let a1 = sim.addWindow(title: "a1", appName: "A", frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        wm.manage(window: a1, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let a2 = sim.addWindow(title: "a2", appName: "A", frame: CGRect(x: 0, y: 40, width: 500, height: 500),
                               ownPid: a1.pid)
        wm.manage(window: a2, focusIt: true); _ = pump()
        sim.refocusWithoutActivating(a1)
        _ = sim.takePendingEvents()
        wm.sweep(); _ = pump()
        expect(wm.currentWorkspace.name == "2",
               "missed focus: a parked focused window doesn't switch the workspace, got \(wm.currentWorkspace.name)")
    }

    // The sweep runs between a focus command and the activation it requested.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        wm.manage(window: a, focusIt: true); wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.focus(.left))
        wm.sweep()
        expect(wm.currentWorkspace.focusedWindow?.window == a,
               "missed focus: the sweep keeps a focus that macOS hasn't applied yet")
        _ = pump()
        expect(sim.frontmostPid() == a.pid, "missed focus: and macOS then applies it")
    }

    // Chrome doesn't always post `windowCreated` for a new window, so shoji
    // adopts it when Chrome activates.
    do {
        let (sim, wm, pump) = makeSim()
        let old = sim.addWindow(title: "old", appName: "Ghostty",
                                frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        wm.manage(window: old, focusIt: true)
        _ = pump()
        let fresh = sim.addWindow(title: "new tab", appName: "Chrome",
                                  frame: CGRect(x: 100, y: 80, width: 800, height: 600))
        sim.userActivates(fresh)
        expect(pump() < 25, "late adoption reaches quiescence")
        expect(wm.currentWorkspace.focusedWindow?.window == fresh,
               "focus follows a window first seen via focus event (Chrome)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let w = sim.addWindow(title: "desktop mockup", appName: "Google Chrome",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        wm.manage(window: w, focusIt: true)
        _ = pump()
        let node = wm.currentWorkspace.focusedWindow
        expect(node?.formattedTitle("{title} - {app}") == "desktop mockup - Google Chrome",
               "title_format renders 'desktop mockup - Google Chrome', got \(node?.formattedTitle("{title} - {app}") ?? "nil")")
        node?.customTitle = "scratch"
        expect(node?.formattedTitle("{title} - {app}") == "scratch", "rename overrides the format verbatim")

        node?.customTitle = nil
        node?.lastKnownTitle = "desktop mockup - Google Chrome"
        expect(node?.formattedTitle("{title} - {app}") == "desktop mockup - Google Chrome",
               "app-name suffix in the window title is not duplicated")
    }

    // A window closes on a background workspace. The invariant check in the
    // pump finds it if it's left in `hiddenWindows`, `assignedFrames` or
    // `temporarilyParked`.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()
        sim.close(b); _ = pump()
        expect(wm.currentWorkspace.name == "1", "closing a background window does not switch workspaces")
        expect(allLeaves(of: wm.currentWorkspace.root).count == 1, "the visible workspace is untouched")
    }

    // A parked app keeps posting focus events, and `focusChanged` drops a
    // hidden app's unless the app is in front.
    do {
        let (sim, wm, pump) = makeSim()
        let t1 = sim.addWindow(title: "t1", appName: "Ghostty",
                               frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        wm.manage(window: t1, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let t2 = sim.addWindow(title: "t2", appName: "Ghostty",
                               frame: CGRect(x: 0, y: 40, width: 800, height: 600), ownPid: t1.pid)
        let c = sim.addWindow(title: "c", appName: "Chrome",
                              frame: CGRect(x: 0, y: 40, width: 800, height: 600))
        wm.manage(window: t2, focusIt: true)
        wm.manage(window: c, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()
        wm.now = { Date().addingTimeInterval(10) }

        wm.handle(.moveToWorkspace(.named("3"))); _ = pump()
        expect(sim.isAppHidden(pid: t1.pid),
               "an app with no windows left on the workspace is hidden, not just parked")

        wm.handleAX(.focusChanged(t1.pid)); _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "first focus event after a move must not switch workspaces, got \(wm.currentWorkspace.name)")
        wm.handleAX(.focusChanged(t1.pid)); _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "a SECOND focus event must not switch workspaces either, got \(wm.currentWorkspace.name)")
        expect(sim.windows[t2]!.hidden && sim.windows[c]!.hidden,
               "no window from another workspace becomes visible")

        wm.handle(.workspace(.named("3"))); _ = pump()
        expect(!sim.windows[t1]!.hidden && sim.windows[t1]!.frame.origin != wm.parkPointForTests,
               "the moved window is visible on its new workspace")
        expect(wm.currentWorkspace.focusedWindow?.window == t1, "and holds focus there")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let t1 = sim.addWindow(title: "t1", appName: "Ghostty",
                               frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        let t2 = sim.addWindow(title: "t2", appName: "Ghostty",
                               frame: CGRect(x: 500, y: 40, width: 500, height: 500), ownPid: t1.pid)
        wm.manage(window: t1, focusIt: true)
        wm.manage(window: t2, focusIt: true); _ = pump()
        wm.handle(.moveToWorkspace(.named("2"))); _ = pump()
        expect(!sim.isAppHidden(pid: t1.pid), "the app keeps a window here, so it stays visible")
        expect(!sim.windows[t1]!.hidden && sim.windows[t1]!.frame.origin != wm.parkPointForTests,
               "the window that stayed behind is still visible")
    }
}

private func testBusyApps() {
    let frame = CGRect(x: 0, y: 40, width: 600, height: 500)

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        let c = sim.addWindow(title: "c", appName: "C", frame: frame)
        for window in [a, b, c] { wm.manage(window: window, focusIt: true) }
        _ = pump()
        sim.unresponsivePids = [a.pid]
        sim.resetCounters()
        for command in [Command.focus(.left), .move(.right), .layout(.tabbed), .layout(.splitV), .workspace(.named("2")),
                        .workspace(.named("1")), .focus(.left), .focus(.right)] {
            wm.handle(command); _ = pump()
        }
        wm.sweep(); _ = pump()
        expect(sim.timeouts == 1, "busy app: shoji only waits for it once, got \(sim.timeouts) timeouts")
        let rows = allLeaves(of: wm.currentWorkspace.root).map(\.window)
        func isLaidOut(_ window: AXWindow) -> Bool {
            let height = mainScreen.frame.height / 3
            let y = mainScreen.frame.minY + height * CGFloat(rows.firstIndex(of: window)!)
            return !sim.windows[window]!.frame.differs(from: CGRect(x: 0, y: y, width: 1440, height: height), tolerance: 2)
        }
        expect(isLaidOut(b) && isLaidOut(c) && !isLaidOut(a), "busy app: the other apps' windows are laid out")
        sim.unresponsivePids = []; _ = pump()
        expect(isLaidOut(a), "busy app: its window is laid out when it answers, got \(sim.windows[a]!.frame)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        wm.managedAppPids = { [a.pid] }
        wm.sweep(); _ = pump()
        // The app hangs after each number of answers while shoji reads its new window.
        for calls in 0..<12 {
            let count = wm.windowCountForTests
            let new = sim.addWindow(title: "new \(calls)", appName: "A", frame: frame, ownPid: a.pid)
            sim.callsUntilHang[a.pid] = calls
            wm.handleAX(.windowCreated(new)); _ = pump()
            sim.callsUntilHang = [:]
            sim.unresponsivePids = []; _ = pump()
            let node = wm.currentWorkspace.allWindows.first { $0.window == new }
            expect(wm.windowCountForTests == count + 1 && node?.parent != nil && node?.lastKnownTitle == "new \(calls)",
                   "busy app: a window it opens is tiled when it answers (hung after \(calls) calls)")
            sim.close(new); _ = pump()
        }
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        sim.unresponsivePids = [a.pid]
        sim.userActivates(a); _ = pump()
        expect(wm.currentWorkspace.name == "2", "busy app: staged; shoji can't read the focused window yet")
        sim.unresponsivePids = []; _ = pump()
        expect(wm.currentWorkspace.name == "1", "busy app: shoji follows the cmd-tab when the app answers")

        wm.handle(.workspace(.named("2"))); _ = pump()
        sim.unresponsivePids = [a.pid]
        sim.userActivates(a); _ = pump()
        wm.handle(.workspace(.named("3"))); _ = pump()
        sim.unresponsivePids = []; _ = pump()
        expect(wm.currentWorkspace.name == "3",
               "busy app: but not if the user has left, got \(wm.currentWorkspace.name)")
    }

    // An app answers while shoji ignores focus events after a wake.
    do {
        let (sim, wm, pump) = makeSim()
        var t = Date()
        wm.now = { t }
        let a1 = sim.addWindow(title: "a1", appName: "A", frame: frame)
        let a2 = sim.addWindow(title: "a2", appName: "A", frame: frame, ownPid: a1.pid)
        wm.manage(window: a1, focusIt: true); wm.manage(window: a2, focusIt: true); _ = pump()
        sim.unresponsivePids = [a1.pid]
        sim.userActivates(a1); _ = pump()
        var alarms: [() -> Void] = []
        let schedule = wm.scheduleAfter
        wm.scheduleAfter = { delay, block in if delay > 1 { alarms.append(block) } else { schedule(delay, block) } }
        wm.systemDidWake("test wake")
        sim.unresponsivePids = []; _ = pump()
        t = t.addingTimeInterval(10)
        for alarm in alarms { alarm() }
        _ = pump()
        for window in [a1, a2] {
            sim.userActivates(window); _ = pump()
            expect(wm.currentWorkspace.focusedWindow?.window == window,
                   "busy app: shoji follows its focus after a wake during which it answered")
        }
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); wm.manage(window: a, focusIt: true); _ = pump()
        sim.unresponsivePids = [a.pid]
        wm.handle(.kill); _ = pump()
        expect(sim.windows[a] != nil, "busy app: staged; it can't close its window yet")
        sim.unresponsivePids = []; _ = pump()
        expect(sim.windows[a] == nil && wm.windowCountForTests == 1, "busy app: it closes the window when it answers")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a1 = sim.addWindow(title: "a1", appName: "A", frame: frame, refusesHide: true)
        wm.manage(window: a1, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(sim.windows[a1]!.frame.origin == wm.parkPointForTests, "busy app: staged; its window is in the corner")
        sim.unresponsivePids = [a1.pid]
        wm.sweep(); _ = pump()
        wm.prepareToExit()
        expect(sim.windows[a1]!.frame.origin != wm.parkPointForTests, "busy app: at exit its window leaves the corner")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: frame, resizable: false)
        wm.manage(window: a, focusIt: true); _ = pump()
        sim.unresponsivePids = [a.pid]
        wm.handle(.fullscreenToggle); _ = pump()
        sim.setTitle("loading", of: a)
        sim.unresponsivePids = []; _ = pump()
        expect(wm.currentWorkspace.allWindows.first?.lastKnownTitle == "loading",
               "busy app: a title that changed is read when the app answers")
        wm.handle(.fullscreenToggle); _ = pump()
        wm.handle(.fullscreenToggle); _ = pump()
        expect(sim.windows[a]!.frame == frame, "busy app: a floating window gets its frame back after fullscreen")
    }

    // Each layout raises the tab, and the app is too slow for the raise.
    do {
        let (sim, wm, pump) = makeSim { $0.defaultLayout = .tabbed }
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: a, focusIt: true); wm.manage(window: b, focusIt: true); _ = pump()
        sim.slowPids = [a.pid]
        sim.resetCounters()
        wm.handle(.focus(.left))
        expect(pump() < 25 && sim.timeouts < 5, "slow app: shoji settles, got \(sim.timeouts) timeouts")
        expect(sim.stack.first == a && wm.currentWorkspace.focusedWindow?.window == a, "slow app: its tab is in front")
    }

    // Each catch-up raises the windows of both apps.
    do {
        let (sim, wm, pump) = makeSim { $0.defaultLayout = .tabbed }
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: a, focusIt: true); wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.split(.vertical))
        let c = sim.addWindow(title: "c", appName: "A", frame: frame, ownPid: a.pid)
        wm.manage(window: c, focusIt: true); _ = pump()
        sim.slowPids = [a.pid, b.pid]
        for command in [Command.focus(.up), .workspace(.named("2")), .workspace(.named("1"))] {
            wm.handle(command)
            expect(pump() < 25, "slow apps: two of them settle after '\(command)'")
        }
        expect(coveredTabs(sim, wm.currentWorkspace).isEmpty, "slow apps: the active tab's windows are in front")
    }

    // The app's focused window is a1 when it answers.
    do {
        let (sim, wm, pump) = makeSim()
        let a1 = sim.addWindow(title: "a1", appName: "A", frame: frame)
        let a2 = sim.addWindow(title: "a2", appName: "A", frame: frame, ownPid: a1.pid)
        wm.manage(window: a2, focusIt: true); wm.manage(window: a1, focusIt: true); _ = pump()
        sim.unresponsivePids = [a1.pid]
        wm.handle(.focus(.left)); _ = pump()
        wm.sweep(); _ = pump()
        sim.unresponsivePids = []; _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == a2 && sim.focusedWindow(pid: a1.pid) == a2,
               "busy app: a focus that shoji requested is requested again")
    }

    do {
        let window = dummyWindow()
        var busy = BusyApps()
        busy.missed(.move(window, to: .zero))
        expect(busy.remove(window.pid) == nil, "busy apps: a write to an app that isn't busy isn't kept")
        _ = busy.insert(window.pid)
        busy.missed(.resize(window, to: frame))
        busy.missed(.move(window, to: CGPoint(x: 7, y: 8)))
        expect(busy.frame(of: window) == CGRect(x: 7, y: 8, width: 600, height: 500),
               "busy apps: a move keeps the size of the write before it")
    }
}

private func testWindowStates() {
    // As in i3, a window moved to another workspace becomes its focused window.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()
        wm.handle(.moveToWorkspace(.named("2"))); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == a,
               "the moved window is focused on the destination, got \(wm.currentWorkspace.focusedWindow?.lastKnownTitle ?? "nil")")
        expect(allLeaves(of: wm.currentWorkspace.root).count == 2, "both windows tile on ws2")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 500, height: 500))
        let f = sim.addWindow(title: "f", appName: "F",
                              frame: CGRect(x: 100, y: 100, width: 300, height: 200))
        wm.manage(window: a, focusIt: true)
        wm.manage(window: f, focusIt: true); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        expect(wm.currentWorkspace.floating.count == 1, "f floats on ws1")
        wm.handle(.moveToWorkspace(.named("2"))); _ = pump()
        expect(wm.currentWorkspace.floating.isEmpty, "f left ws1")
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(wm.currentWorkspace.floating.count == 1, "f arrived on ws2")
        expect(wm.currentWorkspace.focusedWindow?.window == f,
               "a lone floating window on the destination holds focus, got \(wm.currentWorkspace.focusedWindow?.lastKnownTitle ?? "nil")")
        expect(sim.windows[f]!.frame.origin != wm.parkPointForTests,
               "the moved float is restored from the corner, not left parked")
    }

    do {
        let ws = Workspace(name: "1", layout: .splitH)
        let float = WindowNode(window: dummyWindow())
        ws.floating.append(float)
        expect(ws.focusedWindow === float, "float-only workspace names a focused window")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "App", frame: CGRect(x: 0, y: 40, width: 300, height: 500))
        _ = sim.addWindow(title: "b", appName: "App", frame: CGRect(x: 300, y: 40, width: 300, height: 500), ownPid: a.pid)
        _ = sim.addWindow(title: "c", appName: "App", frame: CGRect(x: 600, y: 40, width: 300, height: 500), ownPid: a.pid)
        wm.adoptWindows(of: a.pid)
        _ = pump()
        let order = allLeaves(of: wm.currentWorkspace.root).map(\.lastKnownTitle)
        expect(order == ["a", "b", "c"], "adoption keeps the app's window order, got \(order)")

        wm.handle(.focus(.right)); wm.handle(.focus(.right)); _ = pump()
        let p = sim.addWindow(title: "p", appName: "P", frame: CGRect(x: 0, y: 40, width: 300, height: 500))
        _ = sim.addWindow(title: "q", appName: "P", frame: CGRect(x: 0, y: 40, width: 300, height: 500), ownPid: p.pid)
        wm.adoptWindows(of: p.pid); _ = pump()
        let all = allLeaves(of: wm.currentWorkspace.root).map(\.lastKnownTitle)
        expect(all == ["a", "b", "c", "p", "q"], "adopted batch stays in order next to the focus, got \(all)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        for w in [a, b] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        let homeA = sim.windows[a]!.frame, homeB = sim.windows[b]!.frame
        sim.resetCounters()

        wm.handle(.fullscreenToggle)
        _ = pump()
        expect(sim.setPositionCalls == 0,
               "fullscreen parks nothing, got \(sim.setPositionCalls) setPosition(s)")
        expect(sim.windows[a]!.frame == homeA,
               "fullscreen leaves its sibling's tile alone, got \(sim.windows[a]!.frame)")
        expect(sim.windows[b]!.frame != homeB, "the fullscreen window actually grows")
        expect(sim.visibleMoves == 1, "only the fullscreen window moves, got \(sim.visibleMoves)")

        wm.handle(.fullscreenToggle)
        _ = pump()
        expect(sim.windows[a]!.frame == homeA && sim.windows[b]!.frame == homeB,
               "leaving fullscreen restores exactly the two tiles")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let tile = sim.addWindow(title: "tile", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let float = sim.addWindow(title: "float", appName: "B", frame: CGRect(x: 100, y: 100, width: 300, height: 200))
        wm.manage(window: tile, focusIt: true)
        wm.manage(window: float, focusIt: true); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        let home = sim.windows[float]!.frame
        wm.handle(.fullscreenToggle); _ = pump()
        expect(sim.windows[float]!.frame != home, "a floating window can go fullscreen")
        wm.handle(.fullscreenToggle); _ = pump()
        expect(sim.windows[float]!.frame == home,
               "leaving fullscreen restores a floating window's own frame, got \(sim.windows[float]!.frame)")
    }

    // A minimized window doesn't get a frame from the layout. The invariant check in
    // the pump finds it if the trip to workspace 2 and back leaves it marked
    // hidden.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        for w in [a, b] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        sim.minimize(b); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == a, "focus leaves the minimized window")
        wm.handle(.workspace(.named("2"))); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()
        sim.unminimize(b); _ = pump()
        expect(!sim.windows[b]!.minimized && sim.windows[b]!.frame.origin != wm.parkPointForTests,
               "an unminimized window returns to its tile, got \(sim.windows[b]!.frame.origin)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A",
                              frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        let b = sim.addWindow(title: "b", appName: "B",
                              frame: CGRect(x: 600, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true)
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        wm.handle(.split(.vertical))
        let a2 = sim.addWindow(title: "a2", appName: "A",
                               frame: CGRect(x: 0, y: 40, width: 600, height: 500),
                               ownPid: a.pid)
        wm.manage(window: a2, focusIt: true); _ = pump()
        expect(allLeaves(of: wm.currentWorkspace.root).map(\.lastKnownTitle) == ["a", "a2", "b"],
               "staged: a2 is inside a's split")
        sim.close(a2); _ = pump()
        expect(wm.currentWorkspace.focusedWindow?.window == a,
               "closing the second window of a nested split focuses its split sibling, "
               + "got \(wm.currentWorkspace.focusedWindow?.lastKnownTitle ?? "nil")")
    }

    // As in i3, a background workspace is deleted with its last window.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: CGRect(x: 0, y: 40, width: 600, height: 500))
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()
        sim.close(b); _ = pump()
        wm.handle(.workspace(.next)); _ = pump()
        expect(wm.currentWorkspace.name == "1",
               "`workspace next` skips a workspace emptied in the background, got \(wm.currentWorkspace.name)")
    }

    // A stack with more title bars than fit. The window server moves a window
    // below the display back onto it, so every frame must stay inside.
    do {
        let (sim, wm, pump) = makeSim()
        var windows: [AXWindow] = []
        for i in 0..<50 {
            let w = sim.addWindow(title: "s\(i)", appName: "S",
                                  frame: CGRect(x: 0, y: 40, width: 400, height: 300),
                                  ownPid: windows.first?.pid)
            windows.append(w)
            wm.manage(window: w, focusIt: true)
        }
        _ = pump()
        wm.handle(.layout(.stacked)); _ = pump()
        let outside = windows.filter { !inside(sim.windows[$0]!.frame, mainScreen.frame) }
        expect(outside.isEmpty,
               "tall stack: every window is inside the display, but \(outside.count) are not"
               + " (first frame: \(outside.first.map { "\(sim.windows[$0]!.frame)" } ?? "-"))")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 600, height: 500)
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        let c = sim.addWindow(title: "c", appName: "C", frame: frame)
        wm.manage(window: a, focusIt: true)
        wm.manage(window: b, focusIt: true)
        wm.manage(window: c, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()
        for _ in 0..<3 { wm.sweep(); _ = pump() }
        expect(wm.sweepRepairsForTests.isEmpty,
               "sweep statistics: a sweep with nothing to repair counts nothing, got \(wm.sweepRepairsForTests)")

        sim.vanish(c)
        wm.sweep(); _ = pump()
        expect(wm.sweepRepairsForTests == ["dead window removed": 1],
               "sweep statistics: one dead window, got \(wm.sweepRepairsForTests)")

        // A minimize whose event is lost.
        sim.minimize(b)
        _ = sim.takePendingEvents()
        wm.sweep(); _ = pump()
        expect(wm.sweepRepairsForTests["minimized state corrected"] == 1,
               "sweep statistics: one minimized window, got \(wm.sweepRepairsForTests)")
        wm.sweep(); _ = pump()
        expect(wm.sweepRepairsForTests["minimized state corrected"] == 1,
               "sweep statistics: the next sweep does not count the same window again,"
               + " got \(wm.sweepRepairsForTests)")

        let game = sim.addWindow(title: "game", appName: "Game", frame: frame)
        wm.managedAppPids = { [game.pid] }
        wm.sweep(); _ = pump()
        expect(wm.sweepRepairsForTests["late app adopted"] == 1
                   && wm.sweepRepairsForTests["window adopted"] == nil,
               "sweep statistics: the window of a late app is not counted as an adopted window,"
               + " got \(wm.sweepRepairsForTests)")

        _ = sim.addWindow(title: "game 2", appName: "Game", frame: frame, ownPid: game.pid)
        wm.sweep(); _ = pump()
        expect(wm.sweepRepairsForTests["window adopted"] == 1,
               "sweep statistics: one adopted window, got \(wm.sweepRepairsForTests)")

        // A new AX element whose events are lost.
        _ = sim.churnElement(game)
        _ = sim.takePendingEvents()
        wm.sweep(); _ = pump()
        expect(wm.sweepRepairsForTests["window element re-bound"] == 1
                   && wm.sweepRepairsForTests["window adopted"] == 1
                   && wm.sweepRepairsForTests["dead window removed"] == 1,
               "sweep statistics: one re-bound element, and no other count changes,"
               + " got \(wm.sweepRepairsForTests)")
    }
}

private func testSessions() {
    // Sessions. The next run is a second manager on the same simulator, which
    // keeps its state between the two, as the screen does after a crash.

    /// Each window that is on screen but shouldn't be, or the reverse.
    func screenProblems(_ sim: SimBackend, _ wm: WindowManager) -> [String] {
        let shown = Set(wm.visibleWorkspacesForTests.flatMap { $0.allWindows.map(\.window) })
        var bad: [String] = []
        for (window, s) in sim.windows where !s.minimized {
            let onScreen = !s.hidden && s.frame.origin != wm.parkPointForTests
            if shown.contains(window) != onScreen {
                bad.append("'\(s.title)' is \(onScreen ? "on" : "off") screen")
            }
        }
        return bad.sorted()
    }
    func leaves(_ wm: WindowManager, _ workspace: String) -> [UInt32] {
        wm.leafOrderForTests().first { $0.0 == workspace }?.1 ?? []
    }

    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let floatFrame = CGRect(x: 200, y: 200, width: 300, height: 200)
        let smallFrame = CGRect(x: 600, y: 300, width: 250, height: 150)
        // Workspace 1: tabbed[a1 a2].
        let a1 = sim.addWindow(title: "a1", appName: "A", frame: frame)
        let a2 = sim.addWindow(title: "a2", appName: "A", frame: frame, ownPid: a1.pid)
        wm.manage(window: a1, focusIt: true); wm.manage(window: a2, focusIt: true); _ = pump()
        wm.handle(.layout(.tabbed)); _ = pump()
        // Workspace 2: splith[b splitv[c1 c2]].
        wm.handle(.workspace(.named("2"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        let c1 = sim.addWindow(title: "c1", appName: "C", frame: frame)
        wm.manage(window: b, focusIt: true); wm.manage(window: c1, focusIt: true); _ = pump()
        wm.handle(.split(.vertical)); _ = pump()
        let c2 = sim.addWindow(title: "c2", appName: "C", frame: frame, ownPid: c1.pid)
        wm.manage(window: c2, focusIt: true); _ = pump()
        // Workspace 3: a renamed window, a float and a fullscreen float. All
        // are app B's, which also has a window on workspace 2, so shoji parks
        // them while workspace 2 is shown.
        wm.handle(.workspace(.named("3"))); _ = pump()
        let d = sim.addWindow(title: "d", appName: "B", frame: frame, ownPid: b.pid)
        let g = sim.addWindow(title: "g", appName: "B", frame: smallFrame, ownPid: b.pid, resizable: false)
        let f = sim.addWindow(title: "f", appName: "B", frame: floatFrame, ownPid: b.pid, resizable: false)
        for w in [d, g, f] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        wm.currentWorkspace.allWindows.first { $0.window == d }?.customTitle = "notes"
        wm.handle(.fullscreenToggle); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()

        let session = wm.sessionSnapshot()
        expect(session.workspaces.map(\.name) == ["1", "2", "3"] && session.windows.count == 8,
               "session: staged; three workspaces, eight windows")
        expect(session.workspaces[1].root.children?.count == 2
                && session.workspaces[1].root.children?[1].children?.count == 2,
               "session: staged; workspace 2 has a container in a container")
        expect(session.workspaces[2].fullscreen == sim.windows[f]!.id && sim.windows[f]!.frame != floatFrame,
               "session: staged; workspace 3 has a floating window in fullscreen")

        let file = NSTemporaryDirectory() + "shoji-selftest-session-\(getpid()).json"
        SessionStore.save(session, to: file)
        expect(SessionStore.load(from: file) == session, "session: the file keeps every field")
        var future = session
        future.version = 999
        SessionStore.save(future, to: file)
        expect(SessionStore.load(from: file) == nil, "session: shoji does not use a file of another version")
        try? "{ \"version\": 1 }".write(toFile: file, atomically: true, encoding: .utf8)
        expect(SessionStore.load(from: file) == nil, "session: shoji does not use a file that it cannot read")
        try? FileManager.default.removeItem(atPath: file)
        expect(SessionStore.load(from: file) == nil, "session: no file, no session")

        // A crash after a switch to workspace 1, so the screen and the session
        // differ.
        wm.handle(.workspace(.named("1"))); _ = pump()
        expect(sim.isAppHidden(pid: b.pid) && sim.frontmostPid() == a2.pid,
               "restore: staged; the screen shows workspace 1, the session has workspace 2")
        let (wm2, count2, pump2) = nextRun(sim, session)
        expect(count2 == 8, "restore: shoji found the eight windows, got \(count2)")
        expect(wm2.sessionSnapshot() == session, "restore: the next run has the same workspaces")
        expect(wm2.currentWorkspace.name == "2" && wm2.currentWorkspace.focusedWindow?.window == c2,
               "restore: the user is on the same workspace, with the same window focused")
        expect(sim.frontmostPid() == c2.pid, "restore: the focused window's app is frontmost")
        expect(screenProblems(sim, wm2).isEmpty, "restore: the screen agrees: \(screenProblems(sim, wm2))")
        wm2.handle(.workspace(.named("3"))); _ = pump2()
        expect(sim.windows[g]!.frame == smallFrame, "restore: a floating window returns to its frame")
        expect(wm2.currentWorkspace.allWindows.first { $0.window == d }?.customTitle == "notes",
               "restore: a renamed window keeps its name")
        expect(wm2.currentWorkspace.focusedWindow?.window == f && wm2.currentWorkspace.fullscreen?.window == f,
               "restore: workspace 3 has its floating window focused, in fullscreen")
        wm2.handle(.fullscreenToggle); _ = pump2()
        expect(sim.windows[f]!.frame == floatFrame,
               "restore: after fullscreen, the window returns to the frame that it had before")
        wm2.handle(.fullscreenToggle); _ = pump2()
        wm2.handle(.workspace(.named("1"))); _ = pump2()
        expect(wm2.currentWorkspace.root.layout == .tabbed && wm2.currentWorkspace.focusedWindow?.window == a2,
               "restore: workspace 1 is tabbed, with the second tab focused")
        wm2.handle(.workspace(.named("2"))); _ = pump2()

        var saves: [SessionState] = []
        wm2.saveSession = { saves.append($0) }
        let session2 = wm2.sessionSnapshot()
        wm2.prepareToExit()
        expect(saves == [session2], "exit: shoji saves the session, got \(saves.count) write(s)")
        expect(sim.windows.values.allSatisfy { !$0.hidden && $0.frame.origin != wm2.parkPointForTests },
               "exit: every window is on screen")
        // The user starts shoji from an app on another workspace.
        sim.userActivates(a1)
        _ = sim.takePendingEvents()
        sim.resetCounters()
        let (wm3, count3, pump3) = nextRun(sim, session2)
        expect(sim.promotions == 0,
               "restore after a clean exit: shoji hides the frontmost app after the focus moved,"
               + " got \(sim.promotions) promotion(s)")
        expect(count3 == 8 && wm3.sessionSnapshot() == session2,
               "restore after a clean exit: the next run has the same workspaces")
        expect(screenProblems(sim, wm3).isEmpty,
               "restore after a clean exit: the screen agrees: \(screenProblems(sim, wm3))")
        expect(sim.frontmostPid() == c2.pid, "restore after a clean exit: the focused window's app is frontmost")
        wm3.handle(.workspace(.named("3"))); _ = pump3()
        expect(sim.windows[g]!.frame == smallFrame,
               "restore after a clean exit: a floating window returns to its frame")
        wm3.handle(.workspace(.named("2"))); _ = pump3()

        let extra = sim.addWindow(title: "extra", appName: "N", frame: frame)
        sim.userActivates(b)
        _ = sim.takePendingEvents()
        let (wm4, count4, _) = nextRun(sim, session)
        expect(count4 == 8 && wm4.currentWorkspace.name == "2"
                && wm4.currentWorkspace.allWindows.contains { $0.window == extra },
               "restore: a new window goes to the current workspace")
        expect(sim.frontmostPid() == c2.pid,
               "restore: shoji gives the focus to the focused window of the session")
        sim.vanish(extra)

        // A session with an entry under another app's pid, a window listed
        // twice and a workspace listed twice.
        var wrong = session
        wrong.workspaces[0].root.children?[0].window?.pid = b.pid
        wrong.workspaces[0].root.children?[0].window?.launched = sim.launchTime(pid: b.pid) ?? 0
        if let twice = wrong.workspaces[0].root.children?[1] { wrong.workspaces[0].root.children?.append(twice) }
        wrong.workspaces.append(wrong.workspaces[2])
        let (wm4b, count4b, _) = nextRun(sim, wrong)
        expect(count4b == 7 && leaves(wm4b, "1") == [sim.windows[a2]!.id],
               "restore: shoji does not use a wrong entry, got \(count4b) window(s) and \(leaves(wm4b, "1"))")
        expect(wm4b.leafOrderForTests().map(\.0) == ["1", "2", "3"],
               "restore: shoji makes one workspace for one name, got \(wm4b.leafOrderForTests().map(\.0))")

        // The user moved a floating window after the last save.
        let moved = CGRect(x: 50, y: 60, width: 250, height: 150)
        sim.setFrame(g, moved)
        _ = sim.takePendingEvents()
        let (wm4c, _, pump4c) = nextRun(sim, session)
        wm4c.handle(.workspace(.named("3"))); _ = pump4c()
        expect(sim.windows[g]!.frame == moved,
               "restore: a floating window that is on screen keeps its frame, got \(sim.windows[g]!.frame)")
        wm4c.handle(.workspace(.named("2"))); _ = pump4c()

        sim.vanish(c1)
        let (wm5, count5, _) = nextRun(sim, session)
        let two = wm5.sessionSnapshot().workspaces.first { $0.name == "2" }
        expect(count5 == 7 && leaves(wm5, "2") == [sim.windows[b]!.id, sim.windows[c2]!.id],
               "restore: a closed window is not in the tree")
        expect(two?.root.children?.allSatisfy { $0.window != nil } == true,
               "restore: no container stays for one window")
        expect(wm5.currentWorkspace.focusedWindow?.window == c2, "restore: the focus stays on the window that is left")
        let session5 = wm5.sessionSnapshot()

        wm5.handle(.layout(.tabbed)); wm5.handle(.split(.vertical))
        let wrapped = wm5.sessionSnapshot()
        let (wm6, _, _) = nextRun(sim, wrapped)
        expect(wm6.sessionSnapshot() == wrapped, "restore: a container around one window stays")

        sim.launchTimes[a1.pid] = 1
        let (wm7, count7, _) = nextRun(sim, session5)
        expect(count7 == 5, "restore: shoji does not match a window of another process, got \(count7)")
        expect(wm7.currentWorkspace.allWindows.contains { $0.window == a1 },
               "restore: the window of another process goes to the current workspace")
        expect(wm7.leafOrderForTests().map(\.0) == ["2", "3"],
               "restore: a workspace without a window is gone, got \(wm7.leafOrderForTests().map(\.0))")
        sim.launchTimes[a1.pid] = nil

        sim.unresponsivePids = [a1.pid, b.pid]
        let (wm8, count8, pump8) = nextRun(sim, session5)
        expect(count8 == 1 && leaves(wm8, "1").isEmpty, "restore: staged; apps A and B did not answer")
        sim.unresponsivePids = []
        wm8.adoptWindows(of: a1.pid); wm8.adoptWindows(of: b.pid); _ = pump8()
        expect(leaves(wm8, "1") == [sim.windows[a1]!.id, sim.windows[a2]!.id],
               "restore: late windows return to their workspace, in order, got \(leaves(wm8, "1"))")
        expect(leaves(wm8, "2") == [sim.windows[b]!.id, sim.windows[c2]!.id],
               "restore: a late window returns to its position, got \(leaves(wm8, "2"))")
        expect(wm8.sessionSnapshot().workspaces.first { $0.name == "3" }?.floating.map(\.id)
                == [sim.windows[g]!.id, sim.windows[f]!.id],
               "restore: late floating windows return as floating windows")
        expect(wm8.currentWorkspace.name == "2", "restore: late windows do not move the user")
        expect(screenProblems(sim, wm8).isEmpty, "restore: late windows are off screen: \(screenProblems(sim, wm8))")

        saves = []
        wm8.saveSession = { saves.append($0) }
        wm8.sweep(); wm8.sweep(); _ = pump8()
        expect(saves.count == 1, "save: two sweeps with no change write one time, got \(saves.count)")
        wm8.handle(.moveToWorkspace(.named("9"))); _ = pump8()
        wm8.sweep(); _ = pump8()
        expect(saves.count == 2 && saves.last == wm8.sessionSnapshot(),
               "save: a sweep after a change writes the new workspaces")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        let c1 = sim.addWindow(title: "c1", appName: "C", frame: frame)
        wm.manage(window: b, focusIt: true); wm.manage(window: c1, focusIt: true); _ = pump()
        wm.handle(.split(.vertical)); _ = pump()
        let c2 = sim.addWindow(title: "c2", appName: "C", frame: frame, ownPid: c1.pid)
        wm.manage(window: c2, focusIt: true); _ = pump()
        let session = wm.sessionSnapshot()
        expect(session.workspaces[0].root.layout == "splith" && session.workspaces[0].root.children?.count == 2,
               "restore, tree: staged; splith[b splitv[c1 c2]]")
        sim.vanish(b)
        let (wm2, _, _) = nextRun(sim, session)
        let root = wm2.sessionSnapshot().workspaces[0].root
        expect(root.layout == "splitv" && root.children?.count == 2
                && root.children?.allSatisfy { $0.window != nil } == true,
               "restore, tree: the container that is left becomes the tree, got \(root.layout ?? "-")"
               + " with \(root.children?.count ?? 0) child(ren)")

        let (sim3, wm3, pump3) = makeSim()
        let x = sim3.addWindow(title: "x", appName: "X", frame: frame)
        wm3.manage(window: x, focusIt: true); _ = pump3()
        wm3.handle(.layout(.tabbed)); wm3.handle(.split(.vertical)); _ = pump3()
        let wrapped = wm3.sessionSnapshot()
        expect(wrapped.workspaces[0].root.layout == "tabbed"
                && wrapped.workspaces[0].root.children?.first?.layout == "splitv",
               "restore, tree: staged; tabbed[splitv[x]]")
        let (wm4, _, _) = nextRun(sim3, wrapped)
        expect(wm4.sessionSnapshot() == wrapped, "restore, tree: the only child of a workspace stays a container")
    }

    // After a reboot, a pid and window ID from the session can belong to another
    // window. shoji tells them apart by the process start time.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("5"))); _ = pump()
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        wm.manage(window: b, focusIt: true); _ = pump()
        let session = wm.sessionSnapshot()
        expect(session.outputs.first?.visible == "5" && session.windows.count == 2, "stale session: staged")
        sim.vanish(b)
        expect(wm.sessionSnapshot().windows.map(\.id) == [sim.windows[a]!.id],
               "session: a window of a process that is gone is not in the session")

        let (other, wm2, pump2) = makeSim()
        let x = other.addWindow(title: "x", appName: "X", frame: frame)
        expect(x.pid == a.pid && other.windows[x]!.id == sim.windows[a]!.id,
               "stale session: staged; the same pid and the same window ID")
        other.launchTimes[x.pid] = 7
        expect(wm2.restore(session, pids: [x.pid]) == 0, "stale session: shoji doesn't find a window")
        wm2.adoptWindows(of: x.pid); _ = pump2()
        expect(wm2.currentWorkspace.name == "1" && wm2.currentWorkspace.allWindows.count == 1,
               "stale session: shoji starts as it does without a session, got ws \(wm2.currentWorkspace.name)")
        expect(wm2.leafOrderForTests().count == 1, "stale session: shoji doesn't make a workspace from the session")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("5"))); _ = pump()
        let session = wm.sessionSnapshot()
        let (_, wm2, pump2) = makeSim(on: sim)
        expect(wm2.restore(session, pids: [a.pid]) == 1, "empty workspace: shoji found the window")
        _ = pump2()
        expect(wm2.currentWorkspace.name == "5" && wm2.currentWorkspace.isEmpty,
               "empty workspace: the user is on it again")
        expect(sim.isAppHidden(pid: a.pid) && sim.frontmostPid() == -1,
               "empty workspace: the app of workspace 1 is hidden, and Finder is frontmost")
        expect(wm2.sessionSnapshot() == session, "empty workspace: the next run has the same workspaces")
    }

    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let a = sim.addWindow(title: "a", appName: "A", frame: frame)
        let b = sim.addWindow(title: "b", appName: "B", frame: frame)
        let c = sim.addWindow(title: "c", appName: "C", frame: frame)
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.focusOutput(.direction(.right))); _ = pump()
        wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("7"))); _ = pump()
        wm.manage(window: c, focusIt: true); _ = pump()
        let session = wm.sessionSnapshot()
        expect(wm.visibleWorkspacesForTests.map(\.name) == ["1", "7"] && wm.focusedOutputForTests.name == "Side",
               "displays: staged; Main shows 1, Side shows 7 and has the focus")

        let (_, wm2, pump2) = makeSim(screens: [mainScreen, sideScreen], on: sim)
        expect(wm2.restore(session, pids: [a.pid, b.pid, c.pid]) == 3, "displays: shoji found the three windows")
        _ = pump2()
        expect(wm2.sessionSnapshot() == session, "displays: the next run has the same workspaces")
        expect(wm2.focusedOutputForTests.name == "Side" && sim.frontmostPid() == c.pid,
               "displays: the same display has the focus")
        expect(inside(sim.windows[c]!.frame, sideScreen.frame) && inside(sim.windows[a]!.frame, mainScreen.frame),
               "displays: each window is on its display")

        // A display can have a new ID at the next start (after a new cable)
        // and the same name.
        let renumbered = ScreenInfo(id: 9, name: sideScreen.name, frame: sideScreen.frame, full: sideScreen.full)
        let other = ScreenInfo(id: 8, name: "Other", frame: sideScreen.frame.offsetBy(dx: 1920, dy: 0),
                               full: sideScreen.full.offsetBy(dx: 1920, dy: 0))
        let (_, wm2b, pump2b) = makeSim(screens: [mainScreen, renumbered, other], on: sim)
        expect(wm2b.restore(session, pids: [a.pid, b.pid, c.pid]) == 3, "display by name: shoji found the three windows")
        _ = pump2b()
        expect(wm2b.visibleWorkspacesForTests.map(\.name).prefix(2) == ["1", "7"]
                && wm2b.focusedOutputForTests.name == "Side",
               "display by name: the display with the same name shows its workspace, got"
               + " \(wm2b.visibleWorkspacesForTests.map(\.name)) with the focus on \(wm2b.focusedOutputForTests.name)")
        expect(inside(sim.windows[c]!.frame, sideScreen.frame), "display by name: the window is on that display")

        let twinA = ScreenInfo(id: 1, name: "Twin", frame: mainScreen.frame, full: mainScreen.full)
        let twinB = ScreenInfo(id: 2, name: "Twin", frame: sideScreen.frame, full: sideScreen.full)
        var twins = session
        for i in twins.outputs.indices { twins.outputs[i].name = "Twin" }
        let (_, wm2c, pump2c) = makeSim(screens: [twinA, twinB], on: sim)
        expect(wm2c.restore(twins, pids: [a.pid, b.pid, c.pid]) == 3, "display by ID: shoji found the three windows")
        _ = pump2c()
        expect(wm2c.visibleWorkspacesForTests.map(\.name) == ["1", "7"],
               "display by ID: each display shows its workspace, got \(wm2c.visibleWorkspacesForTests.map(\.name))")

        let laptop = ScreenInfo(id: 5, name: "Laptop", frame: mainScreen.frame, full: mainScreen.full)
        let (_, wm2d, pump2d) = makeSim(screens: [laptop], on: sim)
        expect(wm2d.restore(session, pids: [a.pid, b.pid, c.pid]) == 3, "unknown display: shoji found the three windows")
        _ = pump2d()
        expect(wm2d.leafOrderForTests().map(\.0) == ["1", "2", "7"] && !wm2d.currentWorkspace.isEmpty,
               "unknown display: it has all the workspaces, and shows one with a window")

        let (_, wm3, pump3) = makeSim(screens: [mainScreen], on: sim)
        expect(wm3.restore(session, pids: [a.pid, b.pid, c.pid]) == 3, "one display left: shoji found the three windows")
        _ = pump3()
        expect(wm3.outputs.count == 1 && wm3.leafOrderForTests().map(\.0) == ["1", "2", "7"],
               "one display left: it has all the workspaces, got \(wm3.leafOrderForTests().map(\.0))")
        expect(wm3.currentWorkspace.name == "1" && !sim.isAppHidden(pid: a.pid)
                && sim.isAppHidden(pid: b.pid) && sim.isAppHidden(pid: c.pid),
               "one display left: it shows the workspace that it showed before")
    }
}

private func testResize() {
    func resizeNode(_ wm: WindowManager, _ window: AXWindow) -> WindowNode? {
        wm.currentWorkspace.allWindows.first { $0.window == window }
    }
    func splitFractions(_ split: ContainerNode?) -> [CGFloat] {
        guard let split else { return [] }
        let total = split.children.reduce(0) { $0 + $1.weight }
        return split.children.map { $0.weight / total }
    }
    func nearly(_ a: [CGFloat], _ b: [CGFloat]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 1e-5 }
    }
    let resizeFrame = CGRect(x: 0, y: 40, width: 600, height: 500)
    let growWidth = Command.resize(.change(.width, grow: true, px: 10, ppt: 10))

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: resizeFrame)
        let b = sim.addWindow(title: "b", appName: "B", frame: resizeFrame)
        wm.manage(window: a, focusIt: true); wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        sim.resetCounters()
        wm.handle(growWidth); _ = pump()
        let fractions = splitFractions(wm.currentWorkspace.root)
        expect(nearly(fractions, [0.6, 0.4]),
               "resize: grow width 10 ppt gives the focused window 0.6 of a split of two, got \(fractions)")
        let fa = sim.windows[a]!.frame, fb = sim.windows[b]!.frame, area = mainScreen.frame
        expect(abs(fa.width - area.width * 0.6) < 0.01 && abs(fb.width - area.width * 0.4) < 0.01,
               "resize: the frames are 0.6 and 0.4 of the workspace, got widths \(fa.width) and \(fb.width)")
        expect(fa.minX == area.minX && abs(fa.maxX - fb.minX) < 1e-6 && fa.maxX <= fb.minX + 1e-9
                && abs(fb.maxX - area.maxX) < 1e-6
                && [fa, fb].allSatisfy { $0.minY == area.minY && $0.height == area.height },
               "resize: the two frames tile the workspace with no overlap, got \(fa) and \(fb)")
        expect(sim.setFrameCalls == 2 && sim.setPositionCalls == 0,
               "resize: shoji writes exactly two frames, got \(sim.setFrameCalls) setFrame(s)"
               + " and \(sim.setPositionCalls) setPosition(s)")

        wm.isMouseDown = { true }
        sim.setFrame(a, fa.offsetBy(dx: 150, dy: 60))
        for event in sim.takePendingEvents() { wm.handleAX(event) }
        wm.isMouseDown = { false }
        _ = pump()
        expect(sim.windows[a]!.frame == fa,
               "resize: a dragged tiled window snaps back to its weighted frame \(fa), got \(sim.windows[a]!.frame)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let windows = (0..<3).map { sim.addWindow(title: "w\($0)", appName: "W\($0)", frame: resizeFrame) }
        for w in windows { wm.manage(window: w, focusIt: true) }
        _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        let third: CGFloat = 1 / 3
        wm.handle(growWidth); _ = pump()
        var fractions = splitFractions(wm.currentWorkspace.root)
        expect(nearly(fractions, [third - 0.05, third + 0.1, third - 0.05]),
               "resize: grow width 10 ppt on the middle window takes 5 ppt from each neighbour, got \(fractions)")
        let left = sim.windows[windows[0]]!.frame
        let leftWeight = resizeNode(wm, windows[0])?.weight
        sim.resetCounters()
        wm.handle(.resize(.change(.right, grow: true, px: 10, ppt: 10))); _ = pump()
        fractions = splitFractions(wm.currentWorkspace.root)
        expect(nearly(fractions, [third - 0.05, third + 0.2, third - 0.15]),
               "resize: grow right 10 ppt on the middle window takes 10 ppt from the right neighbour, got \(fractions)")
        expect(sim.windows[windows[0]]!.frame == left && resizeNode(wm, windows[0])?.weight == leftWeight,
               "resize: grow right leaves the left window's frame and weight unchanged, got"
               + " \(sim.windows[windows[0]]!.frame) (was \(left))")
        expect(sim.setFrameCalls + sim.setPositionCalls == 2,
               "resize: grow right only writes the frames of the two windows at the edge,"
               + " got \(sim.setFrameCalls + sim.setPositionCalls) frame write(s)")
    }

    // Amounts in px, which aren't exact fractions of the split.
    do {
        let (sim, wm, pump) = makeSim()
        let windows = (0..<3).map { sim.addWindow(title: "w\($0)", appName: "W\($0)", frame: resizeFrame) }
        for w in windows { wm.manage(window: w, focusIt: true) }
        _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        wm.handle(.resize(.change(.width, grow: true, px: 3, ppt: nil))); _ = pump()
        for (direction, away) in [(ResizeDirection.right, 0), (.left, 2)] {
            let frame = sim.windows[windows[away]]!.frame
            sim.resetCounters()
            wm.handle(.resize(.change(direction, grow: true, px: 3, ppt: nil))); _ = pump()
            expect(sim.windows[windows[away]]!.frame == frame && sim.setFrameCalls + sim.setPositionCalls == 2,
                   "resize: grow \(direction.rawValue) 3 px writes two frames and leaves the frame away from the"
                   + " edge bit-identical, got \(sim.windows[windows[away]]!.frame) (was \(frame)) and"
                   + " \(sim.setFrameCalls + sim.setPositionCalls) frame write(s)")
        }
    }

    do {
        let gap: CGFloat = 10
        func grownFrames(_ change: ResizeArg) -> [CGRect] {
            let (sim, wm, pump) = makeSim { $0.gapsInner = gap }
            let a = sim.addWindow(title: "a", appName: "A", frame: resizeFrame)
            let b = sim.addWindow(title: "b", appName: "B", frame: resizeFrame)
            wm.manage(window: a, focusIt: true); wm.manage(window: b, focusIt: true); _ = pump()
            wm.handle(.focus(.left)); _ = pump()
            wm.handle(.resize(change)); _ = pump()
            return [a, b].map { sim.windows[$0]!.frame }
        }
        // The inner gap is at both edges of the workspace and between the two.
        let extent = mainScreen.frame.width - 3 * gap
        let ppt = 100 / extent * 100
        let byPx = grownFrames(.change(.width, grow: true, px: 100, ppt: nil))
        let byPpt = grownFrames(.change(.width, grow: true, px: 0, ppt: ppt))
        expect(zip(byPx, byPpt).allSatisfy { abs($0.minX - $1.minX) < 0.01 && abs($0.width - $1.width) < 0.01 },
               "resize: grow width 100 px is grow width \(ppt) ppt with an inner gap, got \(byPx) and \(byPpt)")
        expect(abs(byPx[0].width - (extent / 2 + 100)) < 0.01,
               "resize: grow width 100 px makes the window 100 points wider, got a width of \(byPx[0].width)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: resizeFrame)
        let b = sim.addWindow(title: "b", appName: "B", frame: resizeFrame)
        wm.manage(window: a, focusIt: true); wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        let minimum = WindowManager.minimumTileExtent
        let half = mainScreen.frame.width / 2
        sim.resetCounters()
        wm.handle(.resize(.change(.width, grow: true, px: half - minimum + 5, ppt: nil))); _ = pump()
        wm.handle(.resize(.change(.width, grow: false, px: half - minimum + 5, ppt: nil))); _ = pump()
        let weights = wm.currentWorkspace.root.children.map(\.weight)
        expect(sim.setFrameCalls + sim.setPositionCalls == 0 && weights == [1, 1],
               "resize: a resize that would leave a window below minimumTileExtent doesn't change a frame or a weight,"
               + " got \(sim.setFrameCalls + sim.setPositionCalls) frame write(s) and weights \(weights)")
        wm.handle(.resize(.change(.width, grow: false, px: half - minimum - 5, ppt: nil))); _ = pump()
        expect(abs(sim.windows[a]!.frame.width - (minimum + 5)) < 0.01,
               "resize: a resize that leaves each window above minimumTileExtent changes the frames,"
               + " got a width of \(sim.windows[a]!.frame.width)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: resizeFrame)
        let b = sim.addWindow(title: "b", appName: "B", frame: resizeFrame)
        wm.manage(window: a, focusIt: true); wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.split(.vertical)); _ = pump()
        let c = sim.addWindow(title: "c", appName: "C", frame: resizeFrame)
        wm.manage(window: c, focusIt: true); _ = pump()
        wm.handle(.layout(.tabbed)); _ = pump()
        let root = wm.currentWorkspace.root
        let tabs = resizeNode(wm, c)?.parent
        expect(root.layout == .splitH && tabs?.layout == .tabbed && tabs?.parent === root && tabs?.children.count == 2,
               "resize: staged; splith[a tabbed[b c]]")
        wm.handle(growWidth); _ = pump()
        let fractions = splitFractions(root)
        expect(nearly(fractions, [0.4, 0.6]),
               "resize: grow width on a tab grows its tabbed container to 0.6, got \(fractions)")
        let fb = sim.windows[b]!.frame, fc = sim.windows[c]!.frame, area = mainScreen.frame
        expect(fb == fc && abs(fc.minX - (area.minX + area.width * 0.4)) < 0.01 && abs(fc.width - area.width * 0.6) < 0.01,
               "resize: every tab gets the frame of the tabbed container, got \(fb) and \(fc)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: resizeFrame)
        wm.manage(window: a, focusIt: true); _ = pump()
        sim.resetCounters()
        wm.handle(growWidth); _ = pump()
        expect(sim.setFrameCalls + sim.setPositionCalls == 0 && resizeNode(wm, a)?.weight == 1,
               "resize: a single window does not resize, got \(sim.setFrameCalls + sim.setPositionCalls) frame write(s)")
        let b = sim.addWindow(title: "b", appName: "B", frame: resizeFrame)
        wm.manage(window: b, focusIt: true); _ = pump()
        sim.resetCounters()
        wm.handle(.resize(.change(.height, grow: true, px: 10, ppt: 10))); _ = pump()
        wm.handle(.resize(.change(.right, grow: true, px: 10, ppt: 10))); _ = pump()
        let root = wm.currentWorkspace.root
        expect(sim.setFrameCalls + sim.setPositionCalls == 0 && root.children.allSatisfy { $0.weight == 1 },
               "resize: height in a splith, and right on the rightmost window, do nothing,"
               + " got \(sim.setFrameCalls + sim.setPositionCalls) frame write(s)")
        wm.handle(.fullscreenToggle); _ = pump()
        sim.resetCounters()
        wm.handle(.resize(.change(.left, grow: true, px: 10, ppt: 10))); _ = pump()
        expect(sim.setFrameCalls + sim.setPositionCalls == 0 && root.children.allSatisfy { $0.weight == 1 },
               "resize: a resize on a workspace with a fullscreen window does nothing,"
               + " got \(sim.setFrameCalls + sim.setPositionCalls) frame write(s)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: resizeFrame)
        let b = sim.addWindow(title: "b", appName: "B", frame: resizeFrame)
        let c = sim.addWindow(title: "c", appName: "C", frame: resizeFrame)
        for w in [a, b, c] { wm.manage(window: w, focusIt: true) }
        _ = pump()
        wm.handle(.resize(.set(width: ResizeAmount(value: 40, unit: .ppt), height: nil))); _ = pump()
        let root = wm.currentWorkspace.root
        var fractions = splitFractions(root)
        expect(nearly(fractions, [0.3, 0.3, 0.4]),
               "resize: set width 40 ppt gives the window 0.4 and takes the rest evenly from the others, got \(fractions)")
        wm.handle(.focus(.left)); wm.handle(.focus(.left)); _ = pump()
        wm.handle(.resize(.change(.right, grow: true, px: 10, ppt: 6))); _ = pump()
        sim.close(c); _ = pump()
        fractions = splitFractions(root)
        let mean = root.children.reduce(0) { $0 + $1.weight } / CGFloat(root.children.count)
        expect(nearly(fractions, [0.6, 0.4]) && abs(mean - 1) > 0.01,
               "resize: staged; a 60/40 split whose mean weight is not 1, got \(fractions) and a mean of \(mean)")
        let d = sim.addWindow(title: "d", appName: "D", frame: resizeFrame)
        wm.manage(window: d, focusIt: true); _ = pump()
        let total = root.children.reduce(0) { $0 + $1.weight }
        let (fa, fb, fd) = (resizeNode(wm, a)!.weight / total, resizeNode(wm, b)!.weight / total,
                            resizeNode(wm, d)!.weight / total)
        expect(abs(fd - 1.0 / 3) < 1e-5 && abs(fa / fb - 1.5) < 1e-5,
               "resize: a new window in a 60/40 split gets 1/3 and the others keep 3:2, got \(fa), \(fb), \(fd)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: resizeFrame)
        let b = sim.addWindow(title: "b", appName: "B", frame: resizeFrame)
        wm.manage(window: a, focusIt: true); wm.manage(window: b, focusIt: true); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        wm.handle(growWidth); _ = pump()
        wm.handle(.split(.vertical)); _ = pump()
        let a2 = sim.addWindow(title: "a2", appName: "A", frame: resizeFrame, ownPid: a.pid)
        wm.manage(window: a2, focusIt: true); _ = pump()
        let root = wm.currentWorkspace.root
        let wrapper = resizeNode(wm, a2)?.parent
        expect(wrapper !== root && wrapper?.parent === root && wrapper?.children.count == 2,
               "resize: staged; splith[splitv[a a2] b]")
        let width = mainScreen.frame.width * 0.6
        var fractions = splitFractions(root)
        expect(nearly(fractions, [0.6, 0.4]) && abs(sim.windows[a2]!.frame.width - width) < 0.01,
               "resize: the container that split makes around the 60% window has 0.6, got \(fractions)")
        sim.close(a2); _ = pump()
        fractions = splitFractions(root)
        expect(resizeNode(wm, a)?.parent === root && nearly(fractions, [0.6, 0.4])
                && abs(sim.windows[a]!.frame.width - width) < 0.01,
               "resize: closing the second window of that container moves the first one up with 0.6, got \(fractions)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let windows = (0..<3).map { sim.addWindow(title: "w\($0)", appName: "W\($0)", frame: resizeFrame) }
        for w in windows { wm.manage(window: w, focusIt: true) }
        _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        wm.handle(growWidth); _ = pump()
        let weights = windows.map { resizeNode(wm, $0)?.weight }
        let order = { allLeaves(of: wm.currentWorkspace.root).map(\.window) }
        wm.handle(.move(.right)); _ = pump()
        expect(order() == [windows[0], windows[2], windows[1]] && windows.map { resizeNode(wm, $0)?.weight } == weights,
               "resize: move right swaps two windows and each keeps its weight,"
               + " got \(windows.map { resizeNode(wm, $0)?.weight }) for \(weights)")
        wm.handle(.move(.left)); _ = pump()
        expect(order() == windows && windows.map { resizeNode(wm, $0)?.weight } == weights,
               "resize: move left swaps them back and each keeps its weight,"
               + " got \(windows.map { resizeNode(wm, $0)?.weight }) for \(weights)")

        // As in i3, `move down` with no splitv above puts the other windows in
        // a new splith.
        wm.handle(.focus(.right)); _ = pump()
        wm.handle(.move(.down)); _ = pump()
        let root = wm.currentWorkspace.root
        let wrapper = resizeNode(wm, windows[0])?.parent
        let kept = windows.prefix(2).map { resizeNode(wm, $0)?.weight }
        expect(root.layout == .splitV && wrapper?.parent === root && wrapper?.children.count == 2
                && kept == Array(weights.prefix(2)),
               "resize: move down out of a splith puts the other windows in a container where they keep their"
               + " weights, got \(kept) for \(weights.prefix(2))")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let windows = (0..<3).map { sim.addWindow(title: "w\($0)", appName: "W\($0)", frame: resizeFrame) }
        for w in windows { wm.manage(window: w, focusIt: true) }
        _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        wm.handle(growWidth); _ = pump()
        wm.handle(.split(.vertical)); _ = pump()
        let lower = sim.addWindow(title: "lower", appName: "W1", frame: resizeFrame, ownPid: windows[1].pid)
        wm.manage(window: lower, focusIt: true); _ = pump()
        wm.handle(.resize(.change(.height, grow: true, px: 10, ppt: 10))); _ = pump()
        let all = windows + [lower]
        let frames = all.map { sim.windows[$0]!.frame }
        let session = wm.sessionSnapshot()
        let saved = session.workspaces[0].root.children ?? []
        expect(saved.count == 3 && saved.allSatisfy { $0.weight != nil }
                && saved[1].children?.allSatisfy { $0.weight != nil } == true,
               "resize: staged; the session has the weight of each window and container")

        let (wm2, _, _) = nextRun(sim, session)
        expect(all.map { sim.windows[$0]!.frame } == frames && wm2.sessionSnapshot() == session,
               "resize: the next run gives each window its frame, got \(all.map { sim.windows[$0]!.frame }) for \(frames)")

        let file = NSTemporaryDirectory() + "shoji-selftest-resize-session-\(getpid()).json"
        SessionStore.save(session, to: file)
        expect(SessionStore.load(from: file) == session, "resize: the session file keeps each weight")
        func withoutWeights(_ node: SavedNode) -> SavedNode {
            var node = node
            node.weight = nil
            node.children = node.children?.map(withoutWeights)
            return node
        }
        var even = session
        even.workspaces[0].root = withoutWeights(session.workspaces[0].root)
        SessionStore.save(even, to: file)
        let text = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
        let loaded = SessionStore.load(from: file)
        try? FileManager.default.removeItem(atPath: file)
        expect(!text.contains("weight") && loaded == even, "resize: a session file without weights loads")
        _ = nextRun(sim, loaded ?? even)
        let third = mainScreen.frame.width / 3
        let evenFrames = all.map { sim.windows[$0]!.frame }
        expect(evenFrames.allSatisfy { $0.width == third } && evenFrames[1].height == evenFrames[3].height,
               "resize: a session without weights gives an even split, got \(evenFrames)")

        sim.vanish(lower)
        let (wm3, _, _) = nextRun(sim, session)
        let left = windows.map { sim.windows[$0]!.frame }
        expect(resizeNode(wm3, windows[1])?.parent === wm3.currentWorkspace.root
                && zip(left, frames).allSatisfy { $0.minX == $1.minX && $0.width == $1.width },
               "resize: a restored container with one window left gives that window its weight,"
               + " got \(left) for \(frames.prefix(3))")
    }

    // A floating window. `grow` and `shrink` use the px amount, and only
    // `resize set` uses ppt.
    do {
        let (sim, wm, pump) = makeSim()
        let tile = sim.addWindow(title: "tile", appName: "T", frame: resizeFrame)
        let home = CGRect(x: 200, y: 200, width: 400, height: 300)
        let float = sim.addWindow(title: "float", appName: "F", frame: home)
        wm.manage(window: tile, focusIt: true); wm.manage(window: float, focusIt: true); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        expect(resizeNode(wm, float)?.parent == nil && wm.currentWorkspace.focusedWindow?.window == float,
               "resize: staged; a focused floating window")
        let tileFrame = sim.windows[tile]!.frame
        func reset() {
            sim.setFrame(float, home)
            _ = sim.takePendingEvents()
        }
        let wider = CGRect(x: 200, y: 200, width: 410, height: 300)
        let narrower = CGRect(x: 200, y: 200, width: 390, height: 300)
        let taller = CGRect(x: 200, y: 200, width: 400, height: 310)
        let shorter = CGRect(x: 200, y: 200, width: 400, height: 290)
        let cases: [(ResizeDirection, grown: CGRect, shrunk: CGRect)] = [
            (.width, wider, narrower), (.right, wider, narrower),
            (.left, wider.offsetBy(dx: -10, dy: 0), narrower.offsetBy(dx: 10, dy: 0)),
            (.height, taller, shorter), (.down, taller, shorter),
            (.up, taller.offsetBy(dx: 0, dy: -10), shorter.offsetBy(dx: 0, dy: 10)),
        ]
        for (direction, grown, shrunk) in cases {
            for (grow, expected) in [(true, grown), (false, shrunk)] {
                reset()
                wm.handle(.resize(.change(direction, grow: grow, px: 10, ppt: 50))); _ = pump()
                expect(sim.windows[float]!.frame == expected,
                       "resize: \(grow ? "grow" : "shrink") \(direction.rawValue) 10 px or 50 ppt gives a floating window"
                       + " \(expected), got \(sim.windows[float]!.frame)")
            }
        }

        let minimum = WindowManager.minimumTileExtent
        reset()
        wm.handle(.resize(.change(.width, grow: false, px: home.width - minimum + 1, ppt: nil))); _ = pump()
        wm.handle(.resize(.change(.up, grow: false, px: home.height - minimum + 1, ppt: nil))); _ = pump()
        expect(sim.windows[float]!.frame == home,
               "resize: a floating window does not shrink below minimumTileExtent, got \(sim.windows[float]!.frame)")
        wm.handle(.resize(.change(.width, grow: false, px: home.width - minimum, ppt: nil))); _ = pump()
        expect(sim.windows[float]!.frame.width == minimum,
               "resize: a floating window shrinks to minimumTileExtent, got \(sim.windows[float]!.frame)")

        reset()
        wm.handle(.resize(.set(width: ResizeAmount(value: 500, unit: .px),
                               height: ResizeAmount(value: 350, unit: .px)))); _ = pump()
        expect(sim.windows[float]!.frame == CGRect(x: 200, y: 200, width: 500, height: 350),
               "resize: set 500 px 350 px gives a floating window that size at the same top-left corner,"
               + " got \(sim.windows[float]!.frame)")
        wm.handle(.resize(.set(width: nil, height: ResizeAmount(value: 50, unit: .ppt)))); _ = pump()
        expect(sim.windows[float]!.frame == CGRect(x: 200, y: 200, width: 500, height: mainScreen.frame.height / 2),
               "resize: set height 50 ppt gives a floating window half the display's usable height and keeps"
               + " its width, got \(sim.windows[float]!.frame)")
        wm.handle(.resize(.set(width: ResizeAmount(value: 25, unit: .ppt), height: nil))); _ = pump()
        expect(sim.windows[float]!.frame.width == mainScreen.frame.width / 4,
               "resize: set width 25 ppt gives a floating window a quarter of the display's usable width,"
               + " got \(sim.windows[float]!.frame)")
        expect(sim.windows[tile]!.frame == tileFrame,
               "resize: a resize of a floating window leaves the tiled window alone, got \(sim.windows[tile]!.frame)")
    }

    do {
        let (sim, wm, pump) = makeSim()
        let home = CGRect(x: 200, y: 200, width: 400, height: 300)
        let fixed = sim.addWindow(title: "fixed", appName: "F", frame: home, resizable: false)
        wm.manage(window: fixed, focusIt: true); _ = pump()
        sim.resetCounters()
        wm.handle(.resize(.change(.left, grow: true, px: 10, ppt: nil))); _ = pump()
        expect(sim.windows[fixed]!.frame == home && sim.setFrameCalls + sim.setPositionCalls == 0,
               "resize: shoji doesn't write a frame to a floating window that isn't resizable, got \(sim.windows[fixed]!.frame)")
    }

    // The app rounds the height down to a grid, so `grow up` by less than one
    // cell doesn't change the size, and the bottom edge must stay.
    do {
        let (sim, wm, pump) = makeSim()
        let float = sim.addWindow(title: "term", appName: "T",
                                  frame: CGRect(x: 200, y: 200, width: 400, height: 300), heightGrid: 17)
        wm.manage(window: float, focusIt: true); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        sim.setFrame(float, CGRect(x: 200, y: 200, width: 400, height: 300))
        _ = sim.takePendingEvents()
        let home = sim.windows[float]!.frame
        wm.handle(.resize(.change(.up, grow: true, px: 10, ppt: nil))); _ = pump()
        expect(home.height == 289 && sim.windows[float]!.frame == home,
               "resize: grow up on a window whose app refuses the height leaves it at \(home),"
               + " got \(sim.windows[float]!.frame)")
    }

    // The window starts below `minimumTileExtent`, so a grow is applied but a
    // shrink isn't.
    do {
        let (sim, wm, pump) = makeSim()
        let float = sim.addWindow(title: "small", appName: "S",
                                  frame: CGRect(x: 200, y: 200, width: 400, height: 300))
        wm.manage(window: float, focusIt: true); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        sim.setFrame(float, CGRect(x: 200, y: 200, width: 400, height: 80))
        _ = sim.takePendingEvents()
        wm.handle(.resize(.change(.height, grow: true, px: 10, ppt: nil))); _ = pump()
        wm.handle(.resize(.change(.height, grow: false, px: 5, ppt: nil))); _ = pump()
        expect(sim.windows[float]!.frame.height == 90,
               "resize: an 80-point floating window grows to 90 and doesn't shrink again below"
               + " minimumTileExtent, got \(sim.windows[float]!.frame.height)")
    }

    // A child's minimum is `minimumTileExtent` times the windows side by side
    // in it, so [b, c] in splith[a, splith[b, c]] keeps 2 * minimumTileExtent.
    do {
        let (sim, wm, pump) = makeSim()
        let windows = ["a", "b", "c"].map { sim.addWindow(title: $0, appName: $0.uppercased(), frame: resizeFrame) }
        wm.manage(window: windows[0], focusIt: true); wm.manage(window: windows[1], focusIt: true); _ = pump()
        wm.handle(.split(.horizontal)); _ = pump()
        wm.manage(window: windows[2], focusIt: true); _ = pump()
        let root = wm.currentWorkspace.root
        let inner = root.children.last as? ContainerNode
        expect(root.children.count == 2 && inner?.layout == .splitH && inner?.children.count == 2,
               "resize: staged; splith[a, splith[b, c]]")
        wm.handle(.focus(.left)); wm.handle(.focus(.left)); _ = pump()
        sim.resetCounters()
        wm.handle(.resize(.set(width: ResizeAmount(value: 90, unit: .ppt), height: nil))); _ = pump()
        expect(nearly(splitFractions(root), [0.5, 0.5]) && sim.setFrameCalls + sim.setPositionCalls == 0,
               "resize: a resize that leaves two windows \(mainScreen.frame.width * 0.1) points changes nothing,"
               + " got \(splitFractions(root))")
        wm.handle(.resize(.set(width: ResizeAmount(value: 80, unit: .ppt), height: nil))); _ = pump()
        expect(nearly(splitFractions(root), [0.8, 0.2]),
               "resize: a resize that leaves two windows \(mainScreen.frame.width * 0.2) points is applied,"
               + " got \(splitFractions(root))")
    }

    // The weights stay near 1 through many resizes, closes and opens, so a
    // resize step doesn't round to 0.
    do {
        let (sim, wm, pump) = makeSim()
        let side = sim.addWindow(title: "side", appName: "Side", frame: resizeFrame)
        wm.manage(window: side, focusIt: true); _ = pump()
        for round in 0..<20 {
            let main = sim.addWindow(title: "main\(round)", appName: "Main\(round)", frame: resizeFrame)
            wm.manage(window: main, focusIt: true); _ = pump()
            wm.handle(.focus(.left)); _ = pump()
            wm.handle(.resize(.set(width: ResizeAmount(value: 20, unit: .ppt), height: nil))); _ = pump()
            if round < 19 {
                sim.close(main)
                wm.handleAX(.windowDestroyed(main.element, main.pid)); _ = pump()
            }
        }
        let root = wm.currentWorkspace.root
        let weights = root.children.map(\.weight)
        wm.handle(growWidth); _ = pump()
        expect(weights.allSatisfy { $0 > 0.1 } && nearly(splitFractions(root), [0.3, 0.7]),
               "resize: after 20 rounds the weights are near 1 and grow width 10 ppt gives 0.3,"
               + " got weights \(weights) and fractions \(splitFractions(root))")
    }

    // After three sweeps that read b as closed, shoji unmanages it, and
    // `windowCreated` adopts it again.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: resizeFrame)
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2")))
        let b = sim.addWindow(title: "b", appName: "B", frame: resizeFrame)
        let c = sim.addWindow(title: "c", appName: "C", frame: resizeFrame)
        wm.manage(window: b, focusIt: true); wm.manage(window: c, focusIt: true); _ = pump()
        wm.handle(.focus(.left)); _ = pump()
        wm.handle(growWidth); _ = pump()
        expect(nearly(splitFractions(wm.currentWorkspace.root), [0.6, 0.4]), "resize: staged; b has 0.6 on ws 2")
        wm.handle(.workspace(.named("1"))); _ = pump()
        sim.setValid(false, for: b)
        wm.sweep(); wm.sweep(); wm.sweep(); _ = pump()
        sim.setValid(true, for: b)
        wm.handleAX(.windowCreated(b)); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let root = wm.currentWorkspace.root
        expect(root.children.count == 2 && nearly(splitFractions(root), [0.6, 0.4]),
               "resize: an evicted window that shoji adopts again has 0.6 of the split, got \(splitFractions(root))")
    }

    do {
        let forms: [(String, String)] = [
            ("resize grow width", "resize grow width 10 px or 10 ppt"),
            ("resize shrink height", "resize shrink height 10 px or 10 ppt"),
            ("resize grow left 20", "resize grow left 20 px"),
            ("resize shrink right 20 px", "resize shrink right 20 px"),
            ("resize grow up 20 px or 5 ppt", "resize grow up 20 px or 5 ppt"),
            ("resize shrink down 20 or 5", "resize shrink down 20 px or 5 ppt"),
            ("resize set width 300", "resize set width 300 px"),
            ("resize set height 40 ppt", "resize set height 40 ppt"),
            ("resize set 300 px 40 ppt", "resize set width 300 px height 40 ppt"),
            ("resize set width 30 ppt height 200", "resize set width 30 ppt height 200 px"),
            ("resize set 300 height 200 px", "resize set width 300 px height 200 px"),
            ("resize set 0 50 ppt", "resize set height 50 ppt"),
        ]
        for (text, expected) in forms {
            let parsed = try? parseCommand(text.split(separator: " ").map(String.init))
            expect(parsed.map { "\($0)" } == expected,
                   "resize parser: '\(text)' is '\(expected)', got \(parsed.map { "'\($0)'" } ?? "a failure")")
        }
        let malformed = ["resize", "resize grow", "resize grow sideways", "resize grow width ten",
                         "resize grow width 10 ppt", "resize grow width 10 px or", "resize set",
                         "resize set height", "resize set width 10 furlongs", "resize set 10 20 30"]
        for text in malformed {
            let parsed = try? parseCommand(text.split(separator: " ").map(String.init))
            expect(parsed == nil, "resize parser: '\(text)' is rejected, got '\(parsed.map { "\($0)" } ?? "")'")
        }
        var resizeParser = ConfigParser()
        _ = resizeParser.parse(contents: """
        bindsym Mod1+x resize grow sideways
        bindsym Mod1+y resize grow width 10 px or 10 ppt
        """)
        expect(resizeParser.warnings.count == 1 && resizeParser.warnings[0].contains("resize"),
               "resize parser: a malformed resize binding warns and a valid one does not, got \(resizeParser.warnings)")
        let defaults = resizeParser.defaultConfig()
        let bound = ["h", "j", "k", "l"].compactMap { key in
            (try? parseKeyCombo("Mod1+Ctrl+\(key)")).flatMap { defaults.bindings[$0] }.map { "\($0)" }
        }
        expect(bound == ["resize shrink width 10 px or 10 ppt", "resize grow height 10 px or 10 ppt",
                         "resize shrink height 10 px or 10 ppt", "resize grow width 10 px or 10 ppt"],
               "resize parser: the default bindings resize with $mod+Ctrl+h/j/k/l, got \(bound)")
    }

    do {
        var cfg = Config()
        cfg.gapsInner = 7
        cfg.gapsOuter = 3
        let screen = CGRect(x: 0, y: 25, width: 1441, height: 877)
        let inner = screen.insetBy(dx: cfg.gapsOuter + cfg.gapsInner, dy: cfg.gapsOuter + cfg.gapsInner)
        for layout in [LayoutKind.splitH, .splitV] {
            for count in [2, 3, 7] {
                for weight: CGFloat in [1, 0.7] {
                    let even = Workspace(name: "even", layout: layout)
                    for _ in 0..<count { even.root.insert(WindowNode(window: dummyWindow())) }
                    for child in even.root.children { child.weight = weight }
                    let frames = LayoutEngine(config: cfg, globalFocus: nil)
                        .compute(workspace: even, screen: screen).frames.map(\.1)
                    let horizontal = layout == .splitH
                    let share = ((horizontal ? inner.width : inner.height) - cfg.gapsInner * CGFloat(count - 1))
                        / CGFloat(count)
                    var offset = horizontal ? inner.minX : inner.minY
                    var expected: [CGRect] = []
                    for _ in 0..<count {
                        expected.append(horizontal
                            ? CGRect(x: offset, y: inner.minY, width: share, height: inner.height)
                            : CGRect(x: inner.minX, y: offset, width: inner.width, height: share))
                        offset += share + cfg.gapsInner
                    }
                    expect(frames == expected,
                           "resize: \(count) children of weight \(weight) in a \(layout.rawValue) get the same frames"
                           + " as the even division, got \(frames) for \(expected)")
                }
            }
        }
    }
}

private func testAnimation() {
    // Animation. The test sets the time and calls the tick that a 60 Hz timer
    // calls in production.
    final class FrameClock {
        var time = Date()
        var tick: (() -> Void)?
        var running: Bool { tick != nil }
        func advance(_ seconds: TimeInterval) {
            time += seconds
            tick?()
        }
    }
    func attachClock(to wm: WindowManager) -> FrameClock {
        let clock = FrameClock()
        wm.now = { clock.time }
        wm.startFrameClock = { tick in
            clock.tick = tick
            return { clock.tick = nil }
        }
        return clock
    }
    let duration: TimeInterval = 0.2
    let paneFrame = CGRect(x: 0, y: 40, width: 600, height: 500)
    let area = mainScreen.frame
    let halves = [CGRect(x: area.minX, y: area.minY, width: area.width / 2, height: area.height),
                  CGRect(x: area.midX, y: area.minY, width: area.width / 2, height: area.height)]
    /// A manager that animates, with `count` windows side by side. The last
    /// one has the focus.
    func animatedSim(_ count: Int, screens: [ScreenInfo]? = nil)
        -> (SimBackend, WindowManager, () -> Int, FrameClock, [AXWindow]) {
        let (sim, wm, pump) = makeSim(screens: screens) { $0.animationDuration = duration }
        let clock = attachClock(to: wm)
        let windows = (0..<count).map { sim.addWindow(title: "w\($0)", appName: "W\($0)", frame: paneFrame) }
        for w in windows { wm.manage(window: w, focusIt: true) }
        _ = pump()
        return (sim, wm, pump, clock, windows)
    }
    /// Tick at 60 Hz until nothing moves. Returns the frame of `window` after
    /// each tick.
    func runToEnd(_ clock: FrameClock, _ pump: () -> Int, _ sim: SimBackend, watching window: AXWindow) -> [CGRect] {
        var path: [CGRect] = []
        while clock.running, path.count < 100 {
            clock.advance(1.0 / 60)
            _ = pump()
            path.append(sim.windows[window]?.frame ?? .null)
        }
        return path
    }
    /// The frames that the layout gives the windows of the current workspace,
    /// which must be on the main display.
    func targets(_ wm: WindowManager) -> [AXWindow: CGRect] {
        var cfg = Config()
        cfg.titleHeight = 20
        return Dictionary(uniqueKeysWithValues: LayoutEngine(config: cfg, globalFocus: nil)
            .compute(workspace: wm.currentWorkspace, screen: area).frames)
    }
    func atTargets(_ wm: WindowManager, _ sim: SimBackend, _ windows: [AXWindow]) -> Bool {
        let goal = targets(wm)
        return windows.allSatisfy { sim.windows[$0]?.frame == goal[$0] }
    }

    do {
        var animationParser = ConfigParser()
        let parsed = animationParser.parse(contents: "animation_duration 150")
        expect(parsed.animationDuration == 0.15 && animationParser.warnings.isEmpty,
               "animation: animation_duration is in milliseconds, got \(parsed.animationDuration)")
        for bad in ["animation_duration", "animation_duration fast", "animation_duration -5",
                    "animation_duration 1.5"] {
            var badParser = ConfigParser()
            let config = badParser.parse(contents: bad)
            expect(badParser.warnings.count == 1 && config.animationDuration == 0,
                   "animation: '\(bad)' warns and leaves animation off, got \(badParser.warnings)")
        }
        expect(Config().animationDuration == 0, "animation: off by default")
    }

    // With animation off, a layout pass writes each frame at once.
    do {
        let (sim, wm, pump) = makeSim()
        let clock = attachClock(to: wm)
        let a = sim.addWindow(title: "a", appName: "A", frame: paneFrame)
        let b = sim.addWindow(title: "b", appName: "B", frame: paneFrame)
        wm.manage(window: a, focusIt: true); wm.manage(window: b, focusIt: true); _ = pump()
        sim.resetCounters()
        wm.handle(.move(.left)); _ = pump()
        expect(sim.windows[b]!.frame == halves[0] && sim.windows[a]!.frame == halves[1],
               "animation off: the windows are at their frames after the pass")
        expect(sim.setPositionCalls == 2 && sim.setFrameCalls == 0 && !clock.running,
               "animation off: one setPosition per window and no clock, got \(sim.setPositionCalls) setPosition(s),"
               + " \(sim.setFrameCalls) setFrame(s)")
    }

    // A pure move: every step a setPosition, all the same way, and the last
    // step at the target.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        let (a, b) = (w[0], w[1])
        expect(sim.windows[a]!.frame == halves[0] && sim.windows[b]!.frame == halves[1] && !clock.running,
               "animation: new windows get their frames in one step")
        sim.resetCounters()
        wm.handle(.move(.left)); _ = pump()
        expect(sim.windows[b]!.frame == halves[1] && clock.running && wm.animatingForTests == [a, b],
               "animation: the layout pass doesn't write a frame, and starts the clock")
        let path = [halves[1]] + runToEnd(clock, pump, sim, watching: b)
        expect(path.last == halves[0] && sim.windows[a]!.frame == halves[1],
               "animation: a move ends exactly at the targets, got \(path.last!) and \(sim.windows[a]!.frame)")
        expect(path.count > 5 && zip(path, path.dropFirst()).allSatisfy { $1.minX < $0.minX && $1.size == $0.size },
               "animation: the steps of a move go one way and keep the size, got \(path.map(\.minX))")
        expect(sim.setFrameCalls == 0 && sim.setPositionCalls == 2 * (path.count - 1),
               "animation: a pure move is one setPosition per window per step and never a setFrame, got"
               + " \(sim.setPositionCalls) setPosition(s), \(sim.setFrameCalls) setFrame(s)")
        expect(!clock.running && wm.animatingForTests.isEmpty, "animation: the clock stops when nothing moves")
    }

    // Progress comes from the clock. A late tick (a slow app) is further
    // along, and the motion ends when the duration is over, whatever the
    // number of ticks. A resize writes setFrame at each step.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        wm.handle(.focus(.left)); _ = pump()
        sim.resetCounters()
        wm.handle(.resize(.change(.width, grow: true, px: 10, ppt: 10))); _ = pump()
        let goal = targets(wm)[w[0]]!
        clock.advance(duration * 0.75); _ = pump()
        let late = sim.windows[w[0]]!.frame.width
        expect(late > halves[0].width + 0.75 * (goal.width - halves[0].width) && late < goal.width,
               "animation: a late tick is as far along as the clock says, with ease-out, got a width of \(late)")
        clock.advance(duration * 0.2); _ = pump()
        expect(clock.running, "animation: before the end of the duration the window is still in motion")
        clock.advance(duration * 0.1); _ = pump()
        expect(!clock.running && atTargets(wm, sim, w),
               "animation: once the duration is over, the next tick puts the windows at their targets")
        expect(sim.setFrameCalls == 6 && sim.setPositionCalls == 0,
               "animation: a resize is one setFrame per window per step, got \(sim.setFrameCalls) setFrame(s),"
               + " \(sim.setPositionCalls) setPosition(s)")
    }

    // A second pass mid-flight starts the window's new motion from where it
    // is. A window whose target stays keeps its own motion.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(3)
        // w2 slides left, w1 right.
        wm.handle(.move(.left)); _ = pump()
        clock.advance(duration / 2); _ = pump()
        let mid = sim.windows[w[2]]!.frame
        let firstGoal = targets(wm)[w[2]]!
        // w2 goes on to the left edge, w0 slides right.
        wm.handle(.move(.left)); _ = pump()
        expect(sim.windows[w[2]]!.frame == mid, "animation: a pass mid-flight doesn't write a frame")
        clock.advance(duration / 100); _ = pump()
        let x = sim.windows[w[2]]!.frame.minX
        expect(x < mid.minX && x > firstGoal.minX,
               "animation: the new motion starts from the frame in flight (\(mid.minX)), not from the old target"
               + " (\(firstGoal.minX)), got x = \(x)")
        clock.advance(duration / 2); _ = pump()
        expect(atTargets(wm, sim, [w[1]]) && wm.animatingForTests == [w[0], w[2]],
               "animation: a window whose target did not change ends on its first schedule,"
               + " in motion: \(wm.animatingForTests.count)")
        let path = runToEnd(clock, pump, sim, watching: w[2])
        expect(atTargets(wm, sim, w) && zip(path, path.dropFirst()).allSatisfy { $1.minX < $0.minX },
               "animation: after the new target, the window goes one way to it, got \(path.map(\.minX))")
    }

    // A workspace switch ends the motions of the windows that leave. When
    // they come back, they get their frames in one step, before their apps
    // are on screen again.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        wm.handle(.move(.left)); _ = pump()
        clock.advance(duration / 2); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(wm.animatingForTests.isEmpty && !clock.running,
               "animation: a workspace switch ends the motions of the windows that leave")
        sim.resetCounters()
        wm.handle(.workspace(.named("1"))); _ = pump()
        expect(atTargets(wm, sim, w) && !clock.running && sim.visibleMoves == 0,
               "animation: windows that come back are at their frames at once, with no visible motion,"
               + " got \(sim.visibleMoves) visible move(s)")
    }

    // A window that closes mid-flight doesn't get more steps.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(3)
        wm.handle(.move(.left)); _ = pump()
        clock.advance(duration / 2); _ = pump()
        sim.close(w[1]); _ = pump()
        expect(!wm.animatingForTests.contains(w[1]), "animation: a window that closes leaves its motion")
        sim.resetCounters()
        _ = runToEnd(clock, pump, sim, watching: w[2])
        expect(!sim.positionWrites.contains(w[1]) && atTargets(wm, sim, [w[0], w[2]]),
               "animation: the closed window doesn't get a write, and the others end at their targets")
    }

    // A window floated mid-flight keeps its floating frame.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        wm.handle(.move(.left)); _ = pump()
        clock.advance(duration / 2); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        let floated = sim.windows[w[1]]!.frame
        expect(!wm.animatingForTests.contains(w[1]), "animation: a window that floats leaves its motion")
        _ = runToEnd(clock, pump, sim, watching: w[0])
        expect(sim.windows[w[1]]!.frame == floated && atTargets(wm, sim, [w[0]]),
               "animation: no later step moves the floating window, got \(sim.windows[w[1]]!.frame) for \(floated)")
    }

    // Fullscreen: in and out in one step, mid-flight too.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        wm.handle(.move(.left)); _ = pump()
        clock.advance(duration / 2); _ = pump()
        wm.handle(.fullscreenToggle); _ = pump()
        expect(sim.windows[w[1]]!.frame == area && !wm.animatingForTests.contains(w[1]),
               "animation: a window goes fullscreen in one step, got \(sim.windows[w[1]]!.frame)")
        wm.handle(.fullscreenToggle); _ = pump()
        expect(atTargets(wm, sim, [w[1]]) && !wm.animatingForTests.contains(w[1]),
               "animation: a window leaves fullscreen in one step, got \(sim.windows[w[1]]!.frame)")
        _ = runToEnd(clock, pump, sim, watching: w[0])
        expect(atTargets(wm, sim, w), "animation: the other window ends at its target")
    }

    // A display change ends every motion.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        wm.handle(.move(.left)); _ = pump()
        clock.advance(duration / 2); _ = pump()
        wm.screens = { [mainScreen, sideScreen] }
        wm.screensChanged(); _ = pump()
        expect(wm.animatingForTests.isEmpty && !clock.running && atTargets(wm, sim, w),
               "animation: a display change ends every motion, and the windows get their frames in one step")
    }

    // A window sent to the other display leaves its motion at once, before
    // the pass that frames it there, and gets its frame there in one step.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2, screens: [mainScreen, sideScreen])
        wm.handle(.move(.left)); _ = pump()
        clock.advance(duration / 2); _ = pump()
        wm.handle(.moveToOutput(.direction(.right)))
        expect(!wm.animatingForTests.contains(w[1]), "animation: a window sent to another display leaves its motion")
        _ = pump()
        expect(sim.windows[w[1]]!.frame == sideScreen.frame && !wm.animatingForTests.contains(w[1]),
               "animation: on the other display the window is at its frame at once, got \(sim.windows[w[1]]!.frame)")
        _ = runToEnd(clock, pump, sim, watching: w[0])
        expect(atTargets(wm, sim, [w[0]]), "animation: the window that stays ends at its target")
    }

    // The reconcile after a wake writes every frame in one step.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        wm.handle(.move(.left)); _ = pump()
        clock.advance(duration / 2); _ = pump()
        wm.systemDidWake("test wake")
        clock.time += wm.wakeSettleDurationForTests + 1
        _ = pump()
        expect(wm.animatingForTests.isEmpty && !clock.running && atTargets(wm, sim, w),
               "animation: after a wake, every window is at its frame at once")
    }

    // A new window gets its frame in one step while the others move.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        let c = sim.addWindow(title: "c", appName: "C", frame: paneFrame)
        wm.manage(window: c, focusIt: true); _ = pump()
        expect(atTargets(wm, sim, [c]) && wm.animatingForTests == Set(w),
               "animation: a new window is at its frame at once, and the windows already on screen move")
        _ = runToEnd(clock, pump, sim, watching: w[0])
        expect(atTargets(wm, sim, w + [c]), "animation: every window ends at its target")
    }

    // A window whose element churned is the same window on screen, so it
    // moves in steps like the others, also in the first pass after `manage`
    // rebinds it.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        let churned = sim.churnElement(w[0])
        wm.handle(.move(.left)); _ = pump()
        expect(wm.animatingForTests == [churned, w[1]],
               "animation: a window with a new element moves in steps, in motion: \(wm.animatingForTests.count)")
        _ = runToEnd(clock, pump, sim, watching: w[1])
        expect(atTargets(wm, sim, [churned, w[1]]), "animation: the churned window ends at its target")
    }

    // With the mouse button down, the moves of a motion aren't a drag, and no
    // snapback writes the frames again.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        wm.isMouseDown = { true }
        sim.resetCounters()
        wm.handle(.move(.left)); _ = pump()
        _ = runToEnd(clock, pump, sim, watching: w[0])
        wm.isMouseDown = { false }
        _ = pump()
        expect(sim.setFrameCalls == 0 && atTargets(wm, sim, w),
               "animation: a motion is not a drag, got \(sim.setFrameCalls) setFrame(s)")
    }

    // At exit, each window in motion goes to its target.
    do {
        let (sim, wm, pump, clock, w) = animatedSim(2)
        wm.handle(.move(.left)); _ = pump()
        clock.advance(duration / 2); _ = pump()
        wm.prepareToExit()
        expect(atTargets(wm, sim, w) && !clock.running, "animation: at exit the windows are at their targets")
    }

    // A cmd-tab from one app to another that has a window on each workspace.
    // The switch hides both apps. If the frontmost one hid first, macOS would
    // activate the other, and shoji would follow it back.
    do {
        let (sim, wm, pump) = makeSim()
        let frame = CGRect(x: 0, y: 40, width: 800, height: 500)
        let p1 = sim.addWindow(title: "p1", appName: "P", frame: frame)
        wm.manage(window: p1, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("2"))); _ = pump()
        let p2 = sim.addWindow(title: "p2", appName: "P", frame: frame, ownPid: p1.pid)
        wm.manage(window: p2, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("1"))); _ = pump()
        let q = sim.addWindow(title: "q", appName: "Q", frame: frame)
        wm.manage(window: q, focusIt: true); _ = pump()
        expect(sim.frontmostPid() == q.pid && wm.currentWorkspace.name == "1",
               "cmd-tab, two workspaces: staged; Q is frontmost on workspace 1")
        sim.unhideApp(pid: p2.pid)
        sim.userActivates(p2)
        wm.appSwitcher(.opened)
        wm.appSwitcher(.committed)
        _ = pump()
        expect(wm.currentWorkspace.name == "2" && wm.currentWorkspace.focusedWindow?.window == p2,
               "cmd-tab, two workspaces: shoji stays on the workspace of the selected window,"
               + " got ws \(wm.currentWorkspace.name)")
    }
}

private func testFullscreenAndEdges() {
    // A fullscreen window changes between tiled and floating.
    do {
        let (sim, wm, pump) = makeSim()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 0, y: 40, width: 800, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        let tile = sim.windows[a]!.frame
        let area = mainScreen.frame
        let floating = CGRect(x: area.midX - area.width * 0.3, y: area.midY - area.height * 0.3,
                              width: area.width * 0.6, height: area.height * 0.6)
        wm.handle(.fullscreenToggle); _ = pump()
        sim.resetCounters()
        wm.handle(.floatingToggle); _ = pump()
        expect(sim.windows[a]!.frame == area && sim.visibleMoves == 0,
               "float in fullscreen: the window keeps the fullscreen frame, got \(sim.windows[a]!.frame)")
        wm.handle(.fullscreenToggle); _ = pump()
        expect(sim.windows[a]!.frame == floating,
               "float in fullscreen: after fullscreen the window has its floating frame, got \(sim.windows[a]!.frame)")
        sim.setFrame(a, CGRect(x: 100, y: 100, width: 300, height: 300))
        wm.handle(.floatingToggle); _ = pump()
        expect(sim.windows[a]!.frame == tile,
               "float in fullscreen: tiled again, the window is at its tile, got \(sim.windows[a]!.frame)")

        wm.handle(.floatingToggle); _ = pump()
        sim.setFrame(a, CGRect(x: 100, y: 100, width: 300, height: 300))
        wm.handle(.fullscreenToggle); _ = pump()
        wm.handle(.floatingToggle); _ = pump()
        wm.handle(.fullscreenToggle); _ = pump()
        expect(sim.windows[a]!.frame == tile,
               "tile in fullscreen: after fullscreen the window is at its tile, got \(sim.windows[a]!.frame)")
        wm.handle(.floatingToggle); _ = pump()
        expect(sim.windows[a]!.frame == floating,
               "tile in fullscreen: floated later, the window gets a new floating frame, got \(sim.windows[a]!.frame)")
    }

    // `move` toward the edge of a workspace that is split on that axis, with
    // no display in that direction.
    do {
        let (sim, wm, pump) = makeSim()
        var windows: [AXWindow] = []
        for title in ["a", "b", "c"] {
            let window = sim.addWindow(title: title, appName: title.uppercased(),
                                       frame: CGRect(x: 0, y: 40, width: 800, height: 500))
            wm.manage(window: window, focusIt: true); _ = pump()
            windows.append(window)
        }
        let before = windows.map { sim.windows[$0]!.frame }
        wm.handle(.move(.right)); _ = pump()
        expect(windows.map { sim.windows[$0]!.frame } == before,
               "move at the workspace edge changes nothing, got widths "
               + "\(windows.map { sim.windows[$0]!.frame.width })")
        wm.handle(.move(.up)); _ = pump()
        let c = sim.windows[windows[2]]!.frame, a = sim.windows[windows[0]]!.frame
        expect(c.width == mainScreen.frame.width && c.maxY <= a.minY,
               "move up from a horizontal workspace puts the window above the others, got \(c)")
    }
}

private func testSkippedConfigBlocks() {
    // i3's stock config has a resize mode with unmodified keys.
    do {
        var parser = ConfigParser()
        let config = parser.parse(contents: """
        set $mod Mod1
        bindsym $mod+r mode "resize"
        mode "resize" {
            bindsym j resize shrink width 10 px or 10 ppt
            bindsym Return mode "default"
        }
        bar {
            status_command i3status
            colors {
                background #000000
            }
        }
        bindsym $mod+j focus down
        """)
        expect(config.bindings.count == 1,
               "the bindings in a mode block aren't loaded, got \(config.bindings.count) bindings")
        expect(parser.warnings.count == 3,
               "a mode block and a bar block cost one warning each, got \(parser.warnings)")
    }
}

private func testRandomWalks() {
    // Random walks of commands and app events, checked after each step.
    do {
        struct LCG {
            var s: UInt64
            mutating func next(_ n: Int) -> Int {
                s = s &* 6364136223846793005 &+ 1442695040888963407
                return Int((s >> 33) % UInt64(n))
            }
        }
        let commands: [(String, Command)] = [
            ("focus left", .focus(.left)), ("focus right", .focus(.right)),
            ("focus up", .focus(.up)), ("focus down", .focus(.down)),
            ("move left", .move(.left)), ("move right", .move(.right)),
            ("move up", .move(.up)), ("move down", .move(.down)),
            ("split h", .split(.horizontal)), ("split v", .split(.vertical)),
            ("layout tabbed", .layout(.tabbed)), ("layout stacked", .layout(.stacked)),
            ("layout toggle split", .layout(.toggleSplit)),
            ("layout splith", .layout(.splitH)), ("layout splitv", .layout(.splitV)),
            ("workspace 1", .workspace(.named("1"))), ("workspace 2", .workspace(.named("2"))),
            ("workspace 3", .workspace(.named("3"))),
            ("workspace next", .workspace(.next)), ("workspace prev", .workspace(.previous)),
            ("workspace back_and_forth", .workspace(.backAndForth)),
            ("move to ws 1", .moveToWorkspace(.named("1"))),
            ("move to ws 2", .moveToWorkspace(.named("2"))),
            ("move to ws 3", .moveToWorkspace(.named("3"))),
            ("move to ws next", .moveToWorkspace(.next)),
            ("floating toggle", .floatingToggle),
            ("focus mode toggle", .focusModeToggle),
            ("fullscreen toggle", .fullscreenToggle),
            ("kill", .kill),
            ("focus output right", .focusOutput(.direction(.right))),
            ("focus output left", .focusOutput(.direction(.left))),
            ("focus output next", .focusOutput(.next)),
            ("move to output right", .moveToOutput(.direction(.right))),
            ("move to output left", .moveToOutput(.direction(.left))),
            ("focus output up", .focusOutput(.direction(.up))),
            ("move to output down", .moveToOutput(.direction(.down))),
            ("workspace next_on_output", .workspace(.nextOnOutput)),
            ("move workspace to output next", .moveWorkspaceToOutput(.next)),
            ("resize grow width", .resize(.change(.width, grow: true, px: 10, ppt: 10))),
            ("resize shrink height", .resize(.change(.height, grow: false, px: 10, ppt: 10))),
            ("resize grow left 80 px", .resize(.change(.left, grow: true, px: 80, ppt: nil))),
            ("resize set 600 px 40 ppt", .resize(.set(width: ResizeAmount(value: 600, unit: .px),
                                                      height: ResizeAmount(value: 40, unit: .ppt)))),
        ]
        var reported = 0
        // SHOJI_FUZZ_SEED=n replays seed n; SHOJI_DEBUG=1 adds shoji's debug log.
        let onlySeed = ProcessInfo.processInfo.environment["SHOJI_FUZZ_SEED"].flatMap { Int($0) }
        let seedCount = ProcessInfo.processInfo.environment["SHOJI_FUZZ_SEEDS"].flatMap { Int($0) } ?? 500
        for seed in onlySeed.map({ [$0] }) ?? Array(0..<seedCount) {
            var rng = LCG(s: UInt64(seed) &* 2_654_435_761 &+ 12_345)
            let sim = SimBackend()
            var cfg = Config()
            cfg.titleHeight = 20
            cfg.workspaceAutoBackAndForth = seed % 3 == 0
            // The clock moves 1s a step, so a motion lasts about three steps
            // and commands arrive mid-flight.
            cfg.animationDuration = seed % 3 == 2 ? 2.5 : 0
            var frameTick: (() -> Void)?
            let screens = seed % 4 == 1 ? [mainScreen, seed % 8 == 1 ? sideScreen : aboveScreen] : [mainScreen]
            /// A manager on this seed's simulator, and its pump. A second call
            /// makes the next run of shoji.
            func boot() -> (WindowManager, () -> Int) {
                // A real hide takes effect in milliseconds, before
                // `verifyHidden` checks at 0.3 s, so the pump applies the
                // hides and `hideResistant` only gets apps that don't hide.
                let (wm, pump) = pumpedManager(on: sim, config: cfg, screens: screens, appliesDeferredHides: true)
                wm.startFrameClock = { tick in
                    frameTick = tick
                    return { frameTick = nil }
                }
                return (wm, pump)
            }
            let (wm, pump) = boot()
            sim.asyncHides = seed % 2 == 0
            sim.closesSlowly = seed % 3 == 1
            sim.asyncSurveys = seed % 5 < 2
            var clock = Date()
            wm.now = { clock }

            // Two windows per app, so an app can have windows on two workspaces.
            let p1 = sim.addWindow(title: "w0", appName: "A", frame: CGRect(x: 0, y: 40, width: 400, height: 400))
            let p2 = sim.addWindow(title: "w1", appName: "B", frame: CGRect(x: 400, y: 40, width: 400, height: 400))
            let w2 = sim.addWindow(title: "w2", appName: "A", frame: CGRect(x: 0, y: 40, width: 400, height: 400), ownPid: p1.pid)
            let w3 = sim.addWindow(title: "w3", appName: "B", frame: CGRect(x: 400, y: 40, width: 400, height: 400), ownPid: p2.pid)
            // On every fifth seed app A is Finder, so the app that shoji
            // activates on an empty workspace has tiled windows.
            if seed % 5 == 0 { sim.finderPid = p1.pid }
            for w in [p1, p2, w2, w3] { wm.manage(window: w, focusIt: true) }
            _ = pump()
            var appPids = [p1.pid, p2.pid]
            var nextTitle = 4
            var step = 0

            // `invariantViolations` only checks shoji's records. This checks that
            // the simulated screen matches them, except for the windows of a hung
            // app, which can be anywhere until it answers.
            let corner = wm.parkPointForTests
            func worldProblems(_ wm: WindowManager) -> [String] {
                var bad: [String] = []
                let hung = sim.unresponsivePids
                var shown = Set<AXWindow>()
                for (i, ws) in wm.visibleWorkspacesForTests.enumerated() {
                    let output = wm.outputs[i].frame.insetBy(dx: -1, dy: -1)
                    let layout = LayoutEngine(config: cfg, globalFocus: nil).compute(workspace: ws, screen: wm.outputs[i].frame)
                    let tiles = Dictionary(layout.frames) { _, last in last }
                    for node in ws.allWindows where !node.minimized {
                        shown.insert(node.window)
                        guard !hung.contains(node.window.pid), let s = sim.windows[node.window] else { continue }
                        if s.hidden { bad.append("'\(s.title)' should be on screen but its app is hidden") }
                        if s.frameAfterNativeFullscreen != nil {
                            if !sim.isBusy(pid: node.window.pid), wm.outputs[i].id != screens.first(where: { $0.full == s.frame })?.id {
                                bad.append("'\(s.title)' is in macOS fullscreen on another display than \(wm.outputs[i].name)")
                            }
                            continue
                        }
                        if s.frame.origin == corner { bad.append("'\(s.title)' should be on screen but is corner-parked") }
                        if let tile = tiles[node.window], wm.animatingForTests.isEmpty, !sim.isBusy(pid: node.window.pid),
                           s.frame != tile {
                            bad.append("'\(s.title)' has the frame \(s.frame), not its tile \(tile)")
                        }
                        if node.parent != nil, !output.contains(s.frame) {
                            bad.append("'\(s.title)' is tiled on \(wm.outputs[i].name) but its frame \(s.frame) is not inside it")
                        }
                    }
                }
                // Windows in motion can overlap. On an empty workspace shoji
                // activates Finder, which can bring its inactive tab on
                // another display to the front.
                if hung.isEmpty, wm.animatingForTests.isEmpty, sim.finderPid == nil || wm.currentWorkspace.focusedWindow != nil {
                    bad += wm.visibleWorkspacesForTests.flatMap { coveredTabs(sim, $0) }
                }
                // SimBackend always completes shoji's focus request, unless the
                // window is gone. A hung app can be in front with its windows
                // off screen.
                let held = wm.heldHidePidsForTests.subtracting(hung)
                let asked = wm.currentWorkspace.focusedWindow?.window
                let frontIsHung = sim.frontmostPid().map(hung.contains) ?? false
                if !held.isEmpty, !frontIsHung, asked.map({ sim.windows[$0] != nil }) ?? true {
                    bad.append("shoji still holds the hide of pids \(held.sorted())")
                }
                // An app in `heldHides` isn't hidden yet. Its windows are in the corner, but
                // those of a busy app stay on screen until the hide.
                for (w, s) in sim.windows.sorted(by: { $0.value.title < $1.value.title })
                where !shown.contains(w) && !s.minimized && !held.contains(w.pid) && !hung.contains(w.pid) {
                    // The user can have swiped to another Space.
                    if !s.hidden && s.frame.origin != corner && !sim.onOtherSpace.contains(w) {
                        bad.append("'\(s.title)' is off-workspace but visible on screen")
                    }
                }
                return bad
            }

            func allAnswer() {
                sim.unresponsivePids.removeAll()
                sim.callsUntilHang.removeAll()
                sim.slowPids.removeAll()
            }

            func randomEvent(_ pick: Int) -> String {
                let live = sim.windows.sorted { ($0.key.pid, $0.value.id) < ($1.key.pid, $1.value.id) }.map(\.key)
                switch pick {
                case 0:
                    let pid = appPids[rng.next(appPids.count)]
                    let w = sim.addWindow(title: "w\(nextTitle)", appName: "A",
                                          frame: CGRect(x: 0, y: 40, width: 400, height: 400),
                                          ownPid: pid)
                    nextTitle += 1
                    wm.handleAX(.windowCreated(w))
                    return "open window on pid \(pid)"
                case 1:
                    let count = 1 + rng.next(3)
                    var pid: pid_t?
                    for _ in 0..<count {
                        let w = sim.addWindow(title: "w\(nextTitle)", appName: "C",
                                              frame: CGRect(x: 0, y: 40, width: 400, height: 400),
                                              ownPid: pid)
                        nextTitle += 1
                        pid = w.pid
                    }
                    appPids.append(pid!)
                    wm.adoptWindows(of: pid!)
                    return "app launches with \(count) window(s)"
                case 2:
                    guard !live.isEmpty else { return "close (none)" }
                    sim.close(live[rng.next(live.count)])
                    return "close window"
                case 3:
                    guard let node = wm.currentWorkspace.focusedWindow else { return "minimize (none)" }
                    sim.minimize(node.window)
                    return "minimize focused"
                case 4:
                    guard let w = live.first(where: { sim.windows[$0]?.minimized == true }) else {
                        return "unminimize (none)"
                    }
                    sim.unminimize(w)
                    return "unminimize"
                case 5:
                    guard !live.isEmpty else { return "cmd-tab (none)" }
                    let w = live[rng.next(live.count)]
                    // For one cmd-tab in three, shoji gets the switcher before
                    // the activation, as with a real one, and for one in three
                    // after it, which leaves the app switch pending.
                    if step % 3 == 1 {
                        wm.appSwitcher(.opened)
                        wm.appSwitcher(.committed)
                    }
                    defer {
                        if step % 3 == 2 {
                            wm.appSwitcher(.opened)
                            wm.appSwitcher(.committed)
                        }
                    }
                    // macOS can deliver the activation before or after the
                    // unhide.
                    if sim.isAppHidden(pid: w.pid), rng.next(2) == 0 {
                        sim.cmdTabToHidden(w)
                        return "cmd-tab (hidden, activation first)"
                    }
                    sim.unhideApp(pid: w.pid)
                    sim.userActivates(w)
                    return "cmd-tab"
                case 6:
                    guard !live.isEmpty else { return "churn (none)" }
                    _ = sim.churnElement(live[rng.next(live.count)])
                    return "churn element"
                case 7:
                    sim.settleRequests(includingDeferredHides: true)
                    return "settle hides"
                case 8:
                    wm.sweep()
                    return "sweep"
                case 9:
                    wm.systemDidWake("fuzz wake")
                    clock = clock.addingTimeInterval(wm.wakeSettleDurationForTests + 1)
                    return "wake"
                case 10:
                    let pid = appPids[rng.next(appPids.count)]
                    // An app can also hang while shoji reads its windows.
                    switch rng.next(3) {
                    case 0:
                        sim.unresponsivePids.insert(pid)
                        return "hang pid \(pid)"
                    case 1:
                        sim.callsUntilHang[pid] = rng.next(15)
                        return "hang pid \(pid) soon"
                    default:
                        sim.slowPids.insert(pid)
                        return "slow pid \(pid)"
                    }
                case 11:
                    allAnswer()
                    return "hung apps answer"
                case 12:
                    guard !live.isEmpty else { return "macOS fullscreen (none)" }
                    let w = live[rng.next(live.count)]
                    let isOn = sim.windows[w]!.frameAfterNativeFullscreen != nil
                    sim.setNativeFullscreen(w, on: isOn ? nil : screens[rng.next(screens.count)].full)
                    return "macOS fullscreen \(isOn ? "off" : "on")"
                default:
                    guard !live.isEmpty else { return "vanish (none)" }
                    sim.vanish(live[rng.next(live.count)])
                    return "vanish window"
                }
            }

            // Only `move <direction>` reorders windows. Other steps can add
            // and remove windows, but the rest keep their order.
            // One in macOS fullscreen can leave and join again.
            func orderProblems(_ before: [(String, [UInt32])],
                               _ after: [(String, [UInt32])], except ignored: Set<UInt32>) -> [String] {
                var bad: [String] = []
                for (name, old) in before {
                    guard let new = after.first(where: { $0.0 == name })?.1 else { continue }
                    let survived = old.filter { new.contains($0) && !ignored.contains($0) }
                    let common = new.filter { old.contains($0) && !ignored.contains($0) }
                    if survived != common {
                        bad.append("ws \(name): tree order permuted \(survived) -> \(common)")
                    }
                }
                return bad
            }

            var trace: [String] = []
            var failed = false
            for index in 0...70 {
                let name: String
                let before = wm.leafOrderForTests()
                let wsBefore = wm.currentWorkspace.name
                let knownFullscreen = Set(wm.visibleWorkspacesForTests.flatMap(\.allWindows)
                    .filter { $0.nativeFullscreenDisplay != nil }.map(\.window))
                sim.resetCounters()
                let visibleBefore = wm.visibleWorkspacesForTests.map(\.name)
                // shoji follows a cmd-tab to a hung app when the app answers.
                let switchPending = wm.hasPendingAppSwitchForTests || wm.hasPendingFocusRetryForTests
                step += 1
                if index == 70 {
                    allAnswer()
                    name = "[hung apps answer]"
                } else if rng.next(3) == 0 {
                    name = "[" + randomEvent(rng.next(14)) + "]"
                } else {
                    let (label, command) = commands[rng.next(commands.count)]
                    name = label
                    // On every fifth seed, unhidden apps are active before their
                    // windows show.
                    let showsLate = seed % 5 == 1
                    if showsLate { sim.slowToShow = Set(appPids) }
                    wm.handle(command)
                    if showsLate {
                        deliverActivation(sim, wm)
                        sim.slowToShow = []
                    }
                }
                trace.append(name)
                clock = clock.addingTimeInterval(1)
                if seed % 7 < 3 { deliverActivation(sim, wm) }
                let steps = pump()
                frameTick?()
                var problems = wm.invariantViolations() + worldProblems(wm)
                if !name.hasPrefix("move ") || name.hasPrefix("move to ") {
                    problems += orderProblems(before, wm.leafOrderForTests(),
                                              except: Set(knownFullscreen.compactMap { sim.windows[$0]?.id }))
                }
                // Only a `workspace` command, a cmd-tab, a focus move to the
                // other display or, while an app switch is pending, the next
                // app to come to the front changes the workspace.
                let visibleAfter = wm.visibleWorkspacesForTests.map(\.name)
                // The focused window can turn out to be gone, and its app then
                // focuses its window on the other display.
                let crossedDisplays = visibleAfter == visibleBefore
                    && (name.hasPrefix("focus ") || name.hasPrefix("move ") || name == "[wake]"
                        || name == "[hung apps answer]" || name.hasPrefix("[macOS fullscreen"))
                // A window in macOS fullscreen stays on its display, with the focus.
                let leftFullscreen = name.hasPrefix("move workspace") && !knownFullscreen.isEmpty
                if wm.currentWorkspace.name != wsBefore,
                   !name.hasPrefix("workspace "), !name.contains("cmd-tab"), !crossedDisplays, !leftFullscreen,
                   !switchPending {
                    problems.append("unrequested workspace switch"
                                    + " \(wsBefore) -> \(wm.currentWorkspace.name) on '\(name)'")
                }
                if steps >= 25 { problems.append("pump never quiesced") }
                // The app can go fullscreen before shoji reads it.
                if sim.nativeFullscreenWrites.contains(where: knownFullscreen.contains) { problems.append("shoji moved or resized a window in macOS fullscreen") }
                if !problems.isEmpty {
                    if reported < 8 {
                        reported += 1
                        print("FUZZ seed \(seed): \(problems.joined(separator: " | "))")
                        print("   trace: \(trace.joined(separator: " ; "))")
                        print(wm.debugSnapshot())
                        for (w, s) in sim.windows.sorted(by: { $0.value.title < $1.value.title }) {
                            print("   sim \(s.title) pid=\(w.pid) hidden=\(s.hidden)"
                                  + " min=\(s.minimized) macOS fullscreen=\(s.frameAfterNativeFullscreen != nil) origin=\(s.frame.origin)")
                        }
                    }
                    failures += 1
                    failed = true
                    break
                }
            }
            // From any state the walk reached, the next run must pass every
            // check. When the session, the manager and the simulator have the
            // same windows, it must also have the same workspaces.
            if !failed {
                let session = wm.sessionSnapshot()
                let saved = Set(session.windows.map(\.id))
                let complete = !saved.isEmpty && saved == Set(sim.windows.values.map(\.id))
                    && saved.count == session.windows.count && saved.count == wm.windowCountForTests
                let (next, nextPump) = boot()
                next.now = { clock }
                let pids = Set(sim.windows.keys.map(\.pid)).sorted()
                next.restore(session, pids: pids)
                for pid in pids { next.adoptWindows(of: pid) }
                let steps = nextPump()
                var problems = next.invariantViolations() + worldProblems(next)
                // As in i3, the next run drops an empty workspace unless a
                // display shows it.
                var expected = session
                expected.workspaces.removeAll { ws in
                    ws.root.leaves.isEmpty && ws.floating.isEmpty
                        && !session.outputs.contains { $0.visible == ws.name }
                }
                if complete, next.sessionSnapshot() != expected {
                    problems.append("the next run has other workspaces than the session")
                }
                if steps >= 25 { problems.append("pump never quiesced") }
                if !problems.isEmpty {
                    if reported < 8 {
                        reported += 1
                        print("FUZZ seed \(seed), next run: \(problems.joined(separator: " | "))")
                        print("   trace: \(trace.joined(separator: " ; "))")
                        print("   before:\n\(wm.debugSnapshot())")
                        print("   after:\n\(next.debugSnapshot())")
                        // The session fields that `debugSnapshot` doesn't show.
                        func lines(_ state: SessionState) -> [String] {
                            let encoder = JSONEncoder()
                            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                            let data = (try? encoder.encode(state)) ?? Data()
                            return String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
                        }
                        let (was, now) = (lines(expected), lines(next.sessionSnapshot()))
                        for (i, line) in was.enumerated() where i >= now.count || now[i] != line {
                            print("   session line \(i): \(line.trimmingCharacters(in: .whitespaces))"
                                  + "  ->  \(i < now.count ? now[i].trimmingCharacters(in: .whitespaces) : "(none)")")
                            if i > 0 { print("      (after: \(was[i - 1].trimmingCharacters(in: .whitespaces)))") }
                            break
                        }
                    }
                    failures += 1
                }
            }
        }
    }
}

private func testApp() {
    do {
        let (sim, wm, pump) = makeSim(screens: [mainScreen, sideScreen])
        var names: [String] = []
        wm.onWorkspaceChange = { names.append($0) }
        wm.handle(.reload); _ = pump()
        wm.handle(.workspace(.named("3"))); _ = pump()
        wm.handle(.focusOutput(.named("Side"))); _ = pump()
        wm.handle(.focusOutput(.named("Main"))); _ = pump()
        wm.handle(.reload); _ = pump()
        expect(names == ["1", "3", "2", "3"],
               "workspace name: reported once for each change, got \(names)")

        // An empty workspace is removed when it's hidden, so 2 has a window.
        wm.handle(.focusOutput(.named("Side"))); _ = pump()
        let a = sim.addWindow(title: "a", appName: "A", frame: CGRect(x: 1500, y: 40, width: 600, height: 500))
        wm.manage(window: a, focusIt: true); _ = pump()
        wm.handle(.workspace(.named("4"))); _ = pump()
        wm.handle(.focusOutput(.named("Main"))); _ = pump()
        names = []
        wm.handle(.workspace(.named("2"))); _ = pump()
        expect(names == ["2"],
               "workspace name: the workspace that leaves the other display isn't reported, got \(names)")
    }

    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("shoji-selftest-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: directory) }

    do {
        let path = directory + "/state/lock"
        expect(InstanceLock.acquire(at: path), "lock: free, and its directory is created")
        // `flock` treats a second descriptor like one of another process.
        expect(!InstanceLock.acquire(at: path), "lock: taken")
    }

    do {
        func shell(_ name: String, _ body: String) -> String {
            let path = "\(directory)/\(name)"
            FileManager.default.createFile(atPath: path, contents: Data("#!/bin/sh\n\(body)\n".utf8),
                                           attributes: [.posixPermissions: 0o755])
            return path
        }
        let chatty = shell("chatty", "echo 'Welcome back'\nPATH=/tools/bin:$PATH exec /bin/sh -c \"$3\"")
        expect(AppBundle.loginPath(shell: chatty)?.hasPrefix("/tools/bin:") == true,
               "login PATH: read after what the profile prints")
        let helper = shell("helper", "sleep 5 &\nexec /bin/sh -c \"$3\"")
        expect(AppBundle.loginPath(shell: helper, timeout: 2) != nil,
               "login PATH: read while a program from the profile still runs")
        expect(AppBundle.loginPath(shell: shell("fails", "exit 1")) == nil, "login PATH: nil if the shell fails")
        expect(AppBundle.loginPath(shell: shell("prints", "echo hello")) == nil,
               "login PATH: nil if the output isn't a PATH")
        expect(AppBundle.loginPath(shell: shell("hangs", "exec sleep 60"), timeout: 0.2) == nil,
               "login PATH: nil if the shell hangs")
        expect(AppBundle.loginPath(shell: directory + "/missing") == nil, "login PATH: nil without a shell")
    }
}

private func testLiveBackend() {
    // Checks of `AXBackend`'s real calls, which SimBackend can't cover, on a
    // panel of this process.
    do {
        _ = NSApplication.shared
        let backend = AXBackend()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
                            styleMask: [.borderless], backing: .buffered, defer: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        if panel.windowNumber > 0 {
            let id = UInt32(panel.windowNumber)
            expect(backend.isOSWindowAlive(id: id),
                   "live smoke: our own panel must read as alive (CGWindowList bridging)")
        } else {
            print("note: skipping live window smoke check (no window server)")
        }
        expect(!backend.isOSWindowAlive(id: 0x7FFF_FFF0),
               "live smoke: a bogus window ID must read as dead")
        let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        if let id = onScreen?.first?[kCGWindowNumber as String] as? UInt32 {
            expect(backend.isOSWindowOnScreen(id: id) == true, "live smoke: a window macOS lists as on screen reads as such")
        }
        expect(backend.isOSWindowOnScreen(id: 0x7FFF_FFF0) == nil,
               "live smoke: a bogus window ID can't read as on or off screen")
        let own = backend.launchTime(pid: getpid())
        expect(own != nil && own == backend.launchTime(pid: getpid()),
               "live smoke: a process has one start time")
        expect(own.map { abs(Double($0) / 1_000_000 - Date().timeIntervalSince1970) < 3600 } ?? false,
               "live smoke: the start time of this process is a recent time")
        expect(backend.launchTime(pid: 0x3FFF_FFF0) == nil, "live smoke: no start time for a pid with no process")
        panel.orderOut(nil)
    }
}
