import AppKit

// MARK: - Menu bar item: the current workspace, and a menu

final class MenuBarItem: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let configPath: String
    private let reload: () -> Void
    private let quit: () -> Void

    var workspaceName = "" {
        didSet { item.button?.title = workspaceName }
    }

    init(configPath: String, reload: @escaping () -> Void, quit: @escaping () -> Void) {
        self.configPath = configPath
        self.reload = reload
        self.quit = quit
        super.init()
        item.button?.image = Self.icon
        item.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
            return entry
        }
        if !AXIsProcessTrusted() {
            _ = add("Grant Accessibility Permission…", #selector(openAccessibilitySettings))
            menu.addItem(.separator())
        }
        _ = add("Open Config", #selector(openConfig))
        _ = add("Reload Config", #selector(reloadConfig))
        if AppBundle.isApp {
            _ = add("Open Log", #selector(openLog))
            menu.addItem(.separator())
            add("Start at Login", #selector(toggleStartAtLogin)).state = AppBundle.startsAtLogin ? .on : .off
        }
        menu.addItem(.separator())
        _ = add("Quit Shoji", #selector(quitShoji))
    }

    @objc private func openAccessibilitySettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        NSWorkspace.shared.open(URL(string: pane)!)
    }

    @objc private func openConfig() {
        let files = FileManager.default
        if !files.fileExists(atPath: configPath) {
            guard let example = Bundle.main.path(forResource: "config", ofType: "example") else {
                log("no config at \(configPath); copy config.example there")
                return
            }
            do {
                try files.createDirectory(atPath: (configPath as NSString).deletingLastPathComponent,
                                          withIntermediateDirectories: true)
                try files.copyItem(atPath: example, toPath: configPath)
            } catch {
                log("can't create \(configPath): \(error.localizedDescription)")
                return
            }
        }
        openInTextEditor(configPath)
    }

    @objc private func openLog() { openInTextEditor(AppBundle.logPath) }
    @objc private func reloadConfig() { reload() }
    @objc private func toggleStartAtLogin() { AppBundle.toggleStartAtLogin() }
    @objc private func quitShoji() { quit() }

    /// The config has no file extension, so `NSWorkspace.open` can't pick an app for it.
    private func openInTextEditor(_ path: String) {
        do {
            try Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: ["-t", path])
        } catch {
            log("can't open \(path): \(error.localizedDescription)")
        }
    }

    /// Two sliding panels, each with a lattice.
    private static let icon: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { _ in
            NSColor.black.setStroke()
            let frame = NSBezierPath(roundedRect: NSRect(x: 1.75, y: 1.75, width: 14.5, height: 12.5),
                                     xRadius: 1.5, yRadius: 1.5)
            frame.move(to: NSPoint(x: 9, y: 1.75))
            frame.line(to: NSPoint(x: 9, y: 14.25))
            frame.lineWidth = 1.5
            frame.stroke()
            let lattice = NSBezierPath()
            for y in [6.0, 10.0] {
                lattice.move(to: NSPoint(x: 2, y: y))
                lattice.line(to: NSPoint(x: 16, y: y))
            }
            for x in [5.5, 12.5] {
                lattice.move(to: NSPoint(x: x, y: 2))
                lattice.line(to: NSPoint(x: x, y: 14))
            }
            lattice.lineWidth = 0.75
            lattice.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
