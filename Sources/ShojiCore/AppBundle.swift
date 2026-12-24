import AppKit
import ServiceManagement

// MARK: - Shoji.app: what differs from running `shoji` in a terminal

enum AppBundle {
    static var isApp: Bool { Bundle.main.bundleIdentifier != nil }

    static let logPath = ("~/Library/Logs/Shoji.log" as NSString).expandingTildeInPath
    private static let previousLogPath = ("~/Library/Logs/Shoji.previous.log" as NSString).expandingTildeInPath

    /// macOS opens an app with stderr set to /dev/null. Keeps the log of the
    /// last run too.
    static func logToFileIfStderrIsDiscarded() {
        guard isApp, isNullDevice(STDERR_FILENO) else { return }
        rename(logPath, previousLogPath)
        // A failed `freopen` closes stderr, and the next open file would take its descriptor.
        if freopen(logPath, "a", stderr) == nil { freopen("/dev/null", "a", stderr) }
    }

    private static func isNullDevice(_ file: Int32) -> Bool {
        var opened = stat(), null = stat()
        return fstat(file, &opened) == 0 && stat("/dev/null", &null) == 0 && opened.st_rdev == null.st_rdev
    }

    /// macOS opens an app with a `PATH` that only has the system directories,
    /// so an `exec` binding couldn't find a Homebrew command.
    static func useLoginShellPath() {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        guard let path = loginPath(shell: shell) else {
            log("can't read PATH from \(shell); exec bindings use \(String(cString: getenv("PATH")))")
            return
        }
        setenv("PATH", path, 1)
    }

    /// nil if the shell fails or takes longer than `timeout`.
    static func loginPath(shell: String, timeout: TimeInterval = 3) -> String? {
        // A file, because a program that the profile starts in the background
        // would keep a pipe open after the shell exits.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("shoji-path-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: nil),
              let output = try? FileHandle(forWritingTo: file) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-c", "/usr/bin/printenv PATH"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        guard (try? process.run()) != nil else { return nil }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        // A profile can print too; `printenv` prints the last line.
        let text = try? String(contentsOf: file, encoding: .utf8)
        let last = text?.split(separator: "\n").last.map(String.init)
        return last.flatMap { $0.contains("/") ? $0 : nil }
    }

    static var startsAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    static func toggleStartAtLogin() {
        do {
            if startsAtLogin {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            log("start at login: \(error.localizedDescription)")
        }
        // The user turned it off in System Settings, and can only turn it on there.
        if SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}
