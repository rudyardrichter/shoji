import AppKit
@testable import ShojiCore

// MARK: - Window-system call costs (`dev bench`)

func runAXBench(trials: Int = 20, warmup: Int = 3) -> Int32 {
    guard AXIsProcessTrusted() else {
        log("bench: this binary is not trusted for Accessibility (System Settings > Privacy & Security"
            + " > Accessibility); grant it and rerun")
        return 3
    }
    // NSWorkspace state and notifications require an NSApplication.
    NSApplication.shared.setActivationPolicy(.accessory)
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)

    struct Target {
        let app: NSRunningApplication
        let name: String
        let window: AXWindow
        let origin: CGPoint
        let size: CGSize
    }
    let me = ProcessInfo.processInfo.processIdentifier
    let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
    var targets: [Target] = []
    for app in NSWorkspace.shared.runningApplications
    where app.activationPolicy == .regular && !app.isHidden && app.processIdentifier != me {
        let pid = app.processIdentifier
        guard let windows = windowsOfApp(pid: pid),
              let window = windows.first(where: { $0.isStandard && !$0.isMinimized }),
              let origin = window.position, let size = window.size else { continue }
        targets.append(Target(app: app, name: app.localizedName ?? "pid \(pid)",
                              window: window, origin: origin, size: size))
    }
    guard !targets.isEmpty else {
        log("bench: no visible standard windows to measure against")
        return 1
    }
    let runningShoji = runningShojiPids()
    let visibleOps = runningShoji.isEmpty

    var results: [(op: String, app: String, ns: [UInt64])] = []
    func record(_ op: String, _ target: Target, _ ns: UInt64, trial: Int) {
        guard trial >= warmup else { return }
        if let i = results.firstIndex(where: { $0.op == op && $0.app == target.name }) {
            results[i].ns.append(ns)
        } else {
            results.append((op, target.name, [ns]))
        }
    }
    func timed(_ body: () -> Void) -> UInt64 {
        let t0 = Profiler.now()
        body()
        return Profiler.delta(Profiler.now(), t0)
    }

    let syncOps: [(String, (Target) -> Void)] = [
        ("read title", { _ = $0.window.title }),
        ("read position", { _ = $0.window.position }),
        ("read liveness (role)", { _ = $0.window.liveness }),
        ("read app windows", { _ = windowsOfApp(pid: $0.app.processIdentifier) }),
        ("read app focusedWindow", { _ = focusedWindowOfApp(pid: $0.app.processIdentifier) }),
        ("write position (unchanged)", { $0.window.setPosition($0.origin) }),
        ("write size (unchanged)", { $0.window.setSize($0.size) }),
    ]
    // Interleaved across apps and ops, so drift and background load affect
    // every row alike.
    for trial in 0..<(warmup + trials) {
        for target in targets {
            for (name, run) in syncOps { record(name, target, timed { run(target) }, trial: trial) }
            if target.app.processIdentifier == frontmost,
               let focused = focusedWindowOfApp(pid: target.app.processIdentifier) {
                record("raise (frontmost, already focused)", target, timed { focused.raise() }, trial: trial)
            }
            if visibleOps {
                let nudged = CGPoint(x: target.origin.x + 1, y: target.origin.y)
                record("write position (1px move)", target,
                       timed { target.window.setPosition(trial % 2 == 0 ? nudged : target.origin) }, trial: trial)
            }
        }
    }
    if visibleOps { for target in targets { target.window.setPosition(target.origin) } }

    var lines: [String] = []
    if visibleOps {
        var hidden = Set<pid_t>(), unhidden = Set<pid_t>(), activated = Set<pid_t>()
        let center = NSWorkspace.shared.notificationCenter
        let observers = [
            center.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: nil) {
                if let app = $0.runningApplication { hidden.insert(app.processIdentifier) }
            },
            center.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: nil) {
                if let app = $0.runningApplication { unhidden.insert(app.processIdentifier) }
            },
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) {
                if let app = $0.runningApplication { activated.insert(app.processIdentifier) }
            },
        ]
        defer { observers.forEach(center.removeObserver) }
        // hide, unhide and activate return before the app's state changes.
        func waitFor(_ done: () -> Bool, cap: TimeInterval = 2) -> UInt64? {
            let t0 = Profiler.now()
            let deadline = Date(timeIntervalSinceNow: cap)
            while !done() {
                if Date() > deadline { return nil }
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.0005))
            }
            return Profiler.delta(Profiler.now(), t0)
        }
        var timeouts: [String: Int] = [:]
        func recordWait(_ op: String, _ request: String, _ target: Target, trial: Int, until done: () -> Bool) {
            if let ns = waitFor(done) {
                record(op, target, ns, trial: trial)
            } else {
                timeouts["\(request) \(target.name)", default: 0] += 1
            }
        }
        func settle() { RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05)) }

        let background = targets.filter { $0.app.processIdentifier != frontmost }
        for trial in 0..<(warmup + trials) {
            for target in background {
                let p = target.app.processIdentifier
                hidden.remove(p); unhidden.remove(p)
                target.app.hide()
                recordWait("hide → hidden", "hide", target, trial: trial) {
                    hidden.contains(p) || target.app.isHidden
                }
                target.app.unhide()
                recordWait("unhide → unhidden", "unhide", target, trial: trial) {
                    unhidden.contains(p) || !target.app.isHidden
                }
                settle()
            }
        }
        if let front = targets.first(where: { $0.app.processIdentifier == frontmost }) {
            for trial in 0..<(warmup + trials) {
                for target in background {
                    for step in [target, front] {
                        let p = step.app.processIdentifier
                        activated.remove(p)
                        step.app.activate(options: [])
                        recordWait("activate → frontmost", "activate", step, trial: trial) {
                            activated.contains(p)
                                || NSWorkspace.shared.frontmostApplication?.processIdentifier == p
                        }
                        settle()
                    }
                }
            }
        }
        for (what, n) in timeouts.sorted(by: { $0.key < $1.key }) {
            lines.append("note: \(what) timed out \(n)× (2s cap; an app that refuses to hide, or a busy one)")
        }
    }

    print("dev bench: \(targets.count) app(s), \(trials) trials each after \(warmup) warmup, interleaved")
    print("host: \(Profiler.hostDescription())")
    if !runningShoji.isEmpty {
        print("shoji is running (pid \(runningShoji.map(String.init).joined(separator: ", "))):"
              + " real moves, hide/unhide and activation skipped; quit it to measure those")
    }
    for l in lines { print(l) }
    print()
    print([Profiler.pad("op / app", 38), Profiler.pad("n", -4), Profiler.pad("median", -9),
           Profiler.pad("p25–p75", -19), Profiler.pad("p90", -9), Profiler.pad("max", -9)].joined(separator: " "))
    let order = syncOps.map(\.0) + ["raise (frontmost, already focused)", "write position (1px move)",
                                    "hide → hidden", "unhide → unhidden", "activate → frontmost"]
    func row(_ name: String, _ ns: [UInt64]) -> String {
        let s = ns.sorted()
        let p = { Profiler.percentile(s, $0) }
        return [Profiler.pad(name, 38), Profiler.pad("\(s.count)", -4), Profiler.pad(Profiler.ms(p(0.5)), -9),
                Profiler.pad(Profiler.ms(p(0.25)), -9) + "–" + Profiler.pad(Profiler.ms(p(0.75)), 9),
                Profiler.pad(Profiler.ms(p(0.9)), -9), Profiler.pad(Profiler.ms(s.last ?? 0), -9)].joined(separator: " ")
    }
    for op in order {
        let rows = results.filter { $0.op == op }
        guard !rows.isEmpty else { continue }
        print(row(op, rows.flatMap(\.ns)))
        for r in rows.sorted(by: { Profiler.percentile($0.ns.sorted(), 0.5) > Profiler.percentile($1.ns.sorted(), 0.5) }) {
            print(row("  " + r.app, r.ns))
        }
    }
    return 0
}

private func runningShojiPids() -> [pid_t] {
    let pgrep = Process()
    pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    pgrep.arguments = ["-x", "shoji"]
    let pipe = Pipe()
    pgrep.standardOutput = pipe
    guard (try? pgrep.run()) != nil else { return [] }
    pgrep.waitUntilExit()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return out.split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
}
