import AppKit

// MARK: - Profiler: where the time goes in the live binary (`--profile`).

/// Set by --profile or SHOJI_PROFILE=1 before the manager exists.
var profileEnabled = false

enum Profiler {
    private(set) static var enabled = false
    private static var startedAt: UInt64 = 0

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    static func start() {
        enabled = true
        startedAt = now()
        let center = NSWorkspace.shared.notificationCenter
        let answers: [(Notification.Name, String)] = [
            (NSWorkspace.didHideApplicationNotification, "hide → hidden"),
            (NSWorkspace.didUnhideApplicationNotification, "unhide → unhidden"),
            (NSWorkspace.didActivateApplicationNotification, "focus → frontmost"),
        ]
        for (name, kind) in answers {
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                if let app = note.runningApplication { asyncEnd(kind, pid: app.processIdentifier) }
            }
        }
        log("[prof] profiling; report with `kill -USR1 \(getpid())`, ctrl-T, or on exit")
    }

    // MARK: spans

    final class Span {
        /// Key for the aggregates ("command:workspace")
        let name: String
        /// For the span's log line ("'workspace 2'")
        let label: String
        let startedAt: UInt64
        var busyNs: UInt64 = 0
        var deferredNs: UInt64 = 0
        var ops: [String: (count: Int, ns: UInt64)] = [:]
        var key: (keyToTap: UInt64?, tapToMain: UInt64)?
        var awaitingRelayout = false
        init(name: String, label: String, at: UInt64) {
            self.name = name; self.label = label; self.startedAt = at
        }
    }
    private static var current: Span?
    private static var relayoutParent: Span?
    private static var pendingKey: (eventNs: UInt64?, tapNs: UInt64)?

    /// One unit of main-thread work.
    static func span<T>(_ name: @autoclosure () -> String,
                        label: @autoclosure () -> String? = nil, _ body: () -> T) -> T {
        guard enabled, current == nil else { return body() }
        let name = name()
        let span = Span(name: name, label: label() ?? name, at: now())
        if let key = pendingKey {
            span.key = (key.eventNs.map { delta(key.tapNs, $0) }, delta(span.startedAt, key.tapNs))
            pendingKey = nil
        }
        current = span
        let result = body()
        span.busyNs += delta(now(), span.startedAt)
        current = nil
        settle(span)
        return result
    }

    /// Call when scheduling a relayout; its time is added to the current span.
    static func expectRelayout() {
        guard enabled else { return }
        current?.awaitingRelayout = true
    }

    /// Runs `body` in the span that was current at `expectRelayout`.
    static func relayout(_ body: () -> Void) {
        guard enabled, current == nil else { return body() }
        let span = relayoutParent ?? Span(name: "relayout", label: "relayout", at: now())
        relayoutParent = nil
        span.awaitingRelayout = false
        let t0 = now()
        current = span
        body()
        let dt = delta(now(), t0)
        span.busyNs += dt
        span.deferredNs += dt
        current = nil
        settle(span)
    }

    private static func settle(_ span: Span) {
        if span.awaitingRelayout { relayoutParent = span; return }
        finish(span)
    }

    // MARK: ops

    /// A timed call. `ax.`/`app.`/`cg.` ops are window-system calls; `bars`
    /// and `layout` are ours.
    static func op<T>(_ name: String, pid: pid_t? = nil, _ body: () -> T) -> T {
        guard enabled else { return body() }
        let t0 = now()
        let result = body()
        let dt = delta(now(), t0)
        if let span = current {
            let e = span.ops[name] ?? (0, 0)
            span.ops[name] = (e.count + 1, e.ns + dt)
        }
        opSamples.add(name, dt)
        if let pid {
            appSamples.add("\(name)\t\(pid)", dt)
            if appNames[pid] == nil {
                appNames[pid] = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
            }
        }
        return result
    }

    // MARK: asynchronous requests

    private static var asyncStarts: [String: [pid_t: UInt64]] = [:]

    static func asyncBegin(_ kind: String, pid: pid_t) {
        guard enabled else { return }
        asyncStarts[kind, default: [:]][pid] = now()
    }

    static func asyncEnd(_ kind: String, pid: pid_t) {
        guard enabled, let t0 = asyncStarts[kind]?.removeValue(forKey: pid) else { return }
        asyncSamples.add(kind, delta(now(), t0))
    }

    // MARK: keystroke latency

    /// Called on the main thread before a bound key's command runs, with the
    /// OS's timestamp on the key event and the moment the tap thread received
    /// it.
    static func keyDispatched(eventTimestamp: UInt64, tapNs: UInt64) {
        guard enabled else { return }
        pendingKey = (eventTimestamp == 0 ? nil : normalize(eventTimestamp, near: tapNs), tapNs)
    }

    /// CGEvent timestamps are mach ticks on Apple silicon (24 MHz) and
    /// nanoseconds on Intel; the two scales are 40× apart, so pick by size.
    private static func normalize(_ ts: UInt64, near ns: UInt64) -> UInt64 {
        guard ts < ns / 10 else { return ts }
        var tb = mach_timebase_info()
        mach_timebase_info(&tb)
        return ts * UInt64(tb.numer) / UInt64(tb.denom)
    }

    // MARK: aggregates

    private struct Samples {
        private(set) var values: [String: [UInt64]] = [:]
        mutating func add(_ key: String, _ ns: UInt64) {
            values[key, default: []].append(ns)
            if values[key]!.count > 8192 { values[key]!.removeFirst(4096) }
        }
    }
    private static var opSamples = Samples()
    private static var appSamples = Samples()
    private static var spanSamples = Samples()
    private static var asyncSamples = Samples()
    private static var latencySamples = Samples()
    private static var appNames: [pid_t: String] = [:]
    private static var spanShares: [String: (busy: UInt64, os: UInt64, bars: UInt64)] = [:]

    private static func isOS(_ op: String) -> Bool {
        op.hasPrefix("ax.") || op.hasPrefix("app.") || op.hasPrefix("cg.")
    }

    private static func finish(_ span: Span) {
        spanSamples.add(span.name, span.busyNs)
        var share = spanShares[span.name] ?? (0, 0, 0)
        share.busy += span.busyNs
        for (op, e) in span.ops {
            if isOS(op) { share.os += e.ns } else if op == "bars" { share.bars += e.ns }
        }
        spanShares[span.name] = share
        if let key = span.key {
            if let k = key.keyToTap { latencySamples.add("key → tap", k) }
            latencySamples.add("tap → main", key.tapToMain)
        }
        let always = span.name.hasPrefix("command:") || span.name == "sweep"
        guard always || span.busyNs >= 1_000_000 else { return }
        log("[prof] " + line(for: span))
    }

    private static func line(for span: Span) -> String {
        let ops = span.ops.sorted { $0.value.ns > $1.value.ns }
        let os = ops.filter { isOS($0.key) }
        let osNs = os.reduce(0) { $0 + $1.value.ns }
        let opsNs = ops.reduce(0) { $0 + $1.value.ns }
        var parts = ["\(span.label) \(ms(span.busyNs))"]
        if !os.isEmpty {
            let detail = os.prefix(6).map { "\($0.key)\($0.value.count > 1 ? "×\($0.value.count)" : "") \(ms($0.value.ns))" }
            let more = os.count > 6 ? ", +\(os.count - 6) more" : ""
            parts.append("os \(ms(osNs)) (\(detail.joined(separator: ", "))\(more))")
        }
        for name in ["bars", "layout"] {
            if let e = span.ops[name] { parts.append("\(name) \(ms(e.ns))") }
        }
        parts.append("shoji \(ms(delta(span.busyNs, opsNs)))")
        if span.deferredNs > 0 { parts.append("of which relayout \(ms(span.deferredNs))") }
        if let key = span.key {
            if let k = key.keyToTap { parts.append("key→tap \(ms(k))") }
            parts.append("tap→main \(ms(key.tapToMain))")
        }
        return parts.joined(separator: " · ")
    }

    static func report() {
        guard enabled else { return }
        let elapsed = delta(now(), startedAt)
        let busy = spanShares.values.reduce(0) { $0 + $1.busy }
        var out: [String] = []
        out.append("═══ profile: \(String(format: "%.0f", Double(elapsed) / 1e9))s, main thread busy "
                   + "\(String(format: "%.1f", 100 * Double(busy) / Double(max(elapsed, 1))))%"
                   + " (host: \(hostDescription())) ═══")

        out.append(header("span (main-thread time)", extra: "     os%  bars%  shoji%"))
        for (name, samples) in spanSamples.values.sorted(by: { total($0.value) > total($1.value) }) {
            let share = spanShares[name] ?? (1, 0, 0)
            let pct = { (n: UInt64) in pad(String(format: "%.0f%%", 100 * Double(n) / Double(max(share.busy, 1))), -5) }
            out.append(row(name, samples) + " " + pct(share.os) + " " + pct(share.bars)
                       + " " + pct(delta(share.busy, share.os + share.bars)))
        }

        out.append("")
        out.append(header("op", extra: ""))
        for (name, samples) in opSamples.values.sorted(by: { total($0.value) > total($1.value) }) {
            out.append(row(name, samples))
            guard total(samples) >= 10_000_000 else { continue }
            let perApp = appSamples.values.filter { $0.key.hasPrefix(name + "\t") }
                .map { (appNames[pid_t($0.key.split(separator: "\t")[1])!] ?? "?", $0.value) }
                .sorted { total($0.1) > total($1.1) }
            guard perApp.count > 1 else { continue }
            for (app, s) in perApp.prefix(5) { out.append(row("  " + app, s)) }
        }

        for (title, group) in [("request → OS answer (wall)", asyncSamples), ("keystroke latency", latencySamples)]
        where !group.values.isEmpty {
            out.append("")
            out.append(header(title, extra: ""))
            for (name, samples) in group.values.sorted(by: { $0.key < $1.key }) { out.append(row(name, samples)) }
        }
        for l in out { log("[prof] " + l) }
    }

    // MARK: formatting

    static func ms(_ ns: UInt64) -> String {
        ns < 100_000 ? String(format: "%.0fµs", Double(ns) / 1e3) : String(format: "%.2fms", Double(ns) / 1e6)
    }

    private static func total(_ s: [UInt64]) -> UInt64 { s.reduce(0, +) }

    static func percentile(_ sorted: [UInt64], _ p: Double) -> UInt64 {
        guard !sorted.isEmpty else { return 0 }
        let i = Int((Double(sorted.count - 1) * p).rounded())
        return sorted[max(0, min(sorted.count - 1, i))]
    }

    private static func header(_ title: String, extra: String) -> String {
        [pad(title, 30), pad("n", -6), pad("median", -9), pad("p90", -9), pad("max", -9), pad("total", -9)]
            .joined(separator: " ") + extra
    }

    private static func row(_ name: String, _ samples: [UInt64]) -> String {
        let sorted = samples.sorted()
        return [pad(name, 30), pad("\(samples.count)", -6),
                pad(ms(percentile(sorted, 0.5)), -9), pad(ms(percentile(sorted, 0.9)), -9),
                pad(ms(sorted.last ?? 0), -9), pad(ms(total(samples)), -9)].joined(separator: " ")
    }

    /// Fixed-width cell; a negative width right-aligns.
    static func pad(_ s: String, _ width: Int) -> String {
        let fill = String(repeating: " ", count: max(0, abs(width) - s.count))
        return width < 0 ? fill + s : s + fill
    }

    static func delta(_ a: UInt64, _ b: UInt64) -> UInt64 { a >= b ? a - b : 0 }

    static func commandKind(_ description: String) -> String {
        for prefix in ["move workspace to output", "move to workspace", "move to output", "focus output"]
        where description.hasPrefix(prefix) { return prefix }
        return String(description.split(separator: " ").first ?? "")
    }

    static func hostDescription() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return "\(String(cString: model)), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
    }
}

extension AXEvent {
    var kind: String {
        switch self {
        case .windowCreated: return "windowCreated"
        case .windowDestroyed: return "windowDestroyed"
        case .focusChanged: return "focusChanged"
        case .appActivated: return "appActivated"
        case .titleChanged: return "titleChanged"
        case .windowMovedOrResized: return "movedOrResized"
        case .minimizeChanged: return "minimizeChanged"
        }
    }
}

// MARK: - TimedBackend: a backend with every call timed.

final class TimedBackend: WindowBackend {
    private let inner: WindowBackend
    init(_ inner: WindowBackend) { self.inner = inner }

    func title(of w: AXWindow) -> String? { Profiler.op("ax.title", pid: w.pid) { inner.title(of: w) } }
    func appName(pid: pid_t) -> String? { Profiler.op("app.appName", pid: pid) { inner.appName(pid: pid) } }
    func launchTime(pid: pid_t) -> Int64? { Profiler.op("app.launchTime", pid: pid) { inner.launchTime(pid: pid) } }
    func role(of w: AXWindow) -> String? { Profiler.op("ax.role", pid: w.pid) { inner.role(of: w) } }
    func isStandardWindow(_ w: AXWindow) -> Bool { Profiler.op("ax.isStandard", pid: w.pid) { inner.isStandardWindow(w) } }
    func isResizable(_ w: AXWindow) -> Bool { Profiler.op("ax.isResizable", pid: w.pid) { inner.isResizable(w) } }
    func isTransientPopup(_ w: AXWindow) -> Bool { Profiler.op("ax.isTransientPopup", pid: w.pid) { inner.isTransientPopup(w) } }
    func isMinimized(_ w: AXWindow) -> Bool? { Profiler.op("ax.isMinimized", pid: w.pid) { inner.isMinimized(w) } }
    func nativeFullscreen(of w: AXWindow) -> NativeFullscreen? {
        Profiler.op("ax.nativeFullscreen", pid: w.pid) { inner.nativeFullscreen(of: w) }
    }
    func frame(of w: AXWindow) -> CGRect? { Profiler.op("ax.frame", pid: w.pid) { inner.frame(of: w) } }
    func size(of w: AXWindow) -> CGSize? { Profiler.op("ax.size", pid: w.pid) { inner.size(of: w) } }
    func setFrame(_ w: AXWindow, _ rect: CGRect) { Profiler.op("ax.setFrame", pid: w.pid) { inner.setFrame(w, rect) } }
    func setPosition(_ w: AXWindow, _ p: CGPoint) { Profiler.op("ax.setPosition", pid: w.pid) { inner.setPosition(w, p) } }
    func write(_ writes: [FrameWrite]) { Profiler.op("ax.write") { inner.write(writes) } }
    func raise(_ w: AXWindow) { Profiler.op("ax.raise", pid: w.pid) { inner.raise(w) } }
    func focus(_ w: AXWindow) {
        Profiler.asyncBegin("focus → frontmost", pid: w.pid)
        Profiler.op("ax.focus", pid: w.pid) { inner.focus(w) }
    }
    func close(_ w: AXWindow) { Profiler.op("ax.close", pid: w.pid) { inner.close(w) } }
    func unminimize(_ w: AXWindow) { Profiler.op("ax.unminimize", pid: w.pid) { inner.unminimize(w) } }
    @discardableResult
    func hideApp(pid: pid_t) -> Bool {
        Profiler.asyncBegin("hide → hidden", pid: pid)
        return Profiler.op("app.hide", pid: pid) { inner.hideApp(pid: pid) }
    }
    func unhideApp(pid: pid_t) {
        Profiler.asyncBegin("unhide → unhidden", pid: pid)
        Profiler.op("app.unhide", pid: pid) { inner.unhideApp(pid: pid) }
    }
    @discardableResult
    func activateFallback() -> pid_t? {
        if let pid = inner.fallbackPid() { Profiler.asyncBegin("focus → frontmost", pid: pid) }
        return Profiler.op("app.activateFallback") { inner.activateFallback() }
    }
    func fallbackPid() -> pid_t? { Profiler.op("app.fallbackPid") { inner.fallbackPid() } }
    func isAppHidden(pid: pid_t) -> Bool { Profiler.op("app.isHidden", pid: pid) { inner.isAppHidden(pid: pid) } }
    func frontmostPid() -> pid_t? { Profiler.op("app.frontmost") { inner.frontmostPid() } }
    func windowsOfApp(pid: pid_t) -> [AXWindow]? { Profiler.op("ax.windows", pid: pid) { inner.windowsOfApp(pid: pid) } }
    func focusedWindow(pid: pid_t) -> AXWindow? { Profiler.op("ax.focusedWindow", pid: pid) { inner.focusedWindow(pid: pid) } }
    func windowID(of w: AXWindow) -> UInt32? { Profiler.op("ax.windowID", pid: w.pid) { inner.windowID(of: w) } }
    func isOSWindowAlive(id: UInt32) -> Bool { Profiler.op("cg.isWindowAlive") { inner.isOSWindowAlive(id: id) } }
    func isOSWindowOnScreen(id: UInt32) -> Bool? { Profiler.op("cg.isWindowOnScreen") { inner.isOSWindowOnScreen(id: id) } }
    func observe(pid: pid_t, handler: @escaping (AXEvent) -> Void, ready: @escaping (WindowObserver?) -> Void) {
        inner.observe(pid: pid, handler: handler, ready: ready)
    }
    func isBusy(pid: pid_t) -> Bool { inner.isBusy(pid: pid) }
    func stopSkippingBusyApps() { inner.stopSkippingBusyApps() }
    var onAnswer: (pid_t, [AXWindow]?, MissedCalls) -> Void {
        get { inner.onAnswer }
        set { inner.onAnswer = newValue }
    }
    func survey(pids: [pid_t], windows: [AXWindow], done: @escaping (Survey) -> Void) {
        inner.survey(pids: pids, windows: windows, done: done)
    }
}
