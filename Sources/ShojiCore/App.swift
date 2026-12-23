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

/// Global because a signal handler can't capture a local variable.
private var windowManager: WindowManager!

public func runShoji() {
    readEnvironmentFlags()
    let (configPath, checkOnly, fresh) = parseArguments()
    if debugEnabled { log("debug tracing enabled") }

    var parser = ConfigParser()
    let config: Config
    if FileManager.default.fileExists(atPath: configPath) {
        config = parser.parseFile(at: configPath)
    } else {
        log("no config at \(configPath), using built-in i3-style defaults ($mod = option)")
        config = parser.defaultConfig()
    }
    for warning in parser.warnings { log(warning) }

    if checkOnly {
        print(parser.warnings.isEmpty
              ? "config OK (\(config.bindings.count) bindings)"
              : "config has \(parser.warnings.count) warning(s)")
        exit(parser.warnings.isEmpty ? 0 : 1)
    }

    let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    if !AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary) {
        log("waiting for Accessibility permission (System Settings > Privacy & Security > Accessibility)...")
        while !AXIsProcessTrusted() {
            Thread.sleep(forTimeInterval: 1.0)
        }
        log("permission granted")
    }

    // On the system-wide element, this sets the timeout of every AX call in the
    // process, except calls to an element that has its own timeout.
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    if profileEnabled { Profiler.start() }
    windowManager = WindowManager(config: config, configPath: configPath,
                                  backend: profileEnabled ? TimedBackend(AXBackend()) : AXBackend())

    for sig in [SIGINT, SIGTERM] {
        signal(sig) { _ in
            DispatchQueue.main.async { windowManager.handle(.exit) }
        }
    }
    // ctrl-T in shoji's terminal, or `kill -INFO`.
    signal(SIGINFO) { _ in
        DispatchQueue.main.async {
            windowManager.logSweepStatistics()
            Profiler.report()
        }
    }
    if profileEnabled {
        signal(SIGUSR1) { _ in
            DispatchQueue.main.async { Profiler.report() }
        }
    }

    windowManager.restoreSession = !fresh
    DispatchQueue.main.async {
        windowManager.start()
    }
    app.run()
}
