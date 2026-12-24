import AppKit

private func parseArguments() -> (configPath: String, checkOnly: Bool, fresh: Bool) {
    var configPath = Config.defaultPath
    var checkOnly = false
    var fresh = false
    var args = Array(CommandLine.arguments.dropFirst())
    while let arg = args.first {
        args.removeFirst()
        switch arg {
        case "-c", "--config":
            guard let path = args.first else {
                log("\(arg) requires a path")
                exit(2)
            }
            configPath = (path as NSString).expandingTildeInPath
            args.removeFirst()
        case "-C", "--check":
            checkOnly = true
        case "-d", "--debug":
            debugEnabled = true
        case "--fresh":
            fresh = true
        case "--profile":
            profileEnabled = true
        case "-h", "--help":
            print("""
            usage: shoji [-c <config>] [-C] [-d] [--fresh]
              -c, --config <path>  config file (default: ~/.config/shoji/config)
              -C, --check          validate the config and exit
              -d, --debug          verbose tracing to stderr (also: SHOJI_DEBUG=1)
              --fresh              do not restore the workspaces of the last run
              --profile            time every command, AX call and OS answer (also: SHOJI_PROFILE=1)
            ctrl-T in the terminal of shoji prints the sweep statistics.
            """)
            exit(0)
        default:
            log("unknown argument '\(arg)' (try --help)")
            exit(2)
        }
    }
    return (configPath, checkOnly, fresh)
}

private func isSetInEnvironment(_ name: String) -> Bool {
    guard let value = ProcessInfo.processInfo.environment[name] else { return false }
    return !value.isEmpty && value != "0"
}

func readEnvironmentFlags() {
    debugEnabled = isSetInEnvironment("SHOJI_DEBUG")
    profileEnabled = isSetInEnvironment("SHOJI_PROFILE")
}

/// Global because a signal handler can't capture a local variable. nil until
/// shoji has Accessibility permission.
private var windowManager: WindowManager?

private func quit() {
    guard let windowManager else { exit(0) }
    windowManager.handle(.exit)
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    // macOS quits an app this way at logout.
    func applicationWillTerminate(_ notification: Notification) { quit() }
}

/// Calls `body` on the main queue once the user has granted the permission.
private func whenTrusted(_ body: @escaping () -> Void) {
    let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    if AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary) {
        DispatchQueue.main.async(execute: body)
        return
    }
    log("waiting for Accessibility permission (System Settings > Privacy & Security > Accessibility)...")
    let timer = Timer(timeInterval: 1, repeats: true) { timer in
        guard AXIsProcessTrusted() else { return }
        timer.invalidate()
        log("permission granted")
        body()
    }
    RunLoop.main.add(timer, forMode: .common)
}

private func loadConfig(at path: String) -> (config: Config, warnings: [String]) {
    var parser = ConfigParser()
    let config: Config
    if FileManager.default.fileExists(atPath: path) {
        config = parser.parseFile(at: path)
    } else {
        log("no config at \(path), using built-in i3-style defaults ($mod = option)")
        config = parser.defaultConfig()
    }
    for warning in parser.warnings { log(warning) }
    return (config, parser.warnings)
}

private func checkConfig(at path: String) -> Never {
    let (config, warnings) = loadConfig(at: path)
    print(warnings.isEmpty ? "config OK (\(config.bindings.count) bindings)" : "config has \(warnings.count) warning(s)")
    exit(warnings.isEmpty ? 0 : 1)
}

public func runShoji() {
    readEnvironmentFlags()
    let (configPath, checkOnly, fresh) = parseArguments()
    if checkOnly { checkConfig(at: configPath) }

    // Before the log file is opened, so that a second shoji doesn't rename the
    // log of the first.
    guard InstanceLock.acquire(at: InstanceLock.path) else {
        log("shoji is already running")
        exit(1)
    }
    AppBundle.logToFileIfStderrIsDiscarded()
    if debugEnabled { log("debug tracing enabled") }
    if AppBundle.isApp { AppBundle.useLoginShellPath() }

    // On the system-wide element, this sets the timeout of every AX call in the
    // process, except calls to an element that has its own timeout.
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate

    for sig in [SIGINT, SIGTERM] {
        signal(sig) { _ in DispatchQueue.main.async { quit() } }
    }
    // ctrl-T in shoji's terminal, or `kill -INFO`.
    signal(SIGINFO) { _ in
        DispatchQueue.main.async {
            windowManager?.logSweepStatistics()
            Profiler.report()
        }
    }
    if profileEnabled {
        signal(SIGUSR1) { _ in
            DispatchQueue.main.async { Profiler.report() }
        }
    }

    let menu = MenuBarItem(configPath: configPath, reload: { windowManager?.handle(.reload) }, quit: quit)
    whenTrusted {
        if profileEnabled { Profiler.start() }
        // Read it now; the user can edit it from the menu while the permission is missing.
        let manager = WindowManager(config: loadConfig(at: configPath).config, configPath: configPath,
                                    backend: profileEnabled ? TimedBackend(AXBackend()) : AXBackend())
        manager.restoreSession = !fresh
        manager.onWorkspaceChange = { menu.workspaceName = $0 }
        windowManager = manager
        manager.start()
    }
    // `NSApplication.delegate` is a weak reference.
    withExtendedLifetime(delegate) { app.run() }
}
