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

    /// The app icon in one color: a paper pane with a board above it and one
    /// to its right.
    private static let icon: NSImage = {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            NSBezierPath(roundedRect: NSRect(x: 1, y: 1, width: 14, height: 14), xRadius: 3.25, yRadius: 3.25).addClip()
            NSColor.black.setFill()
            NSRect(x: 1, y: 1, width: 9, height: 9).fill()
            NSColor.black.withAlphaComponent(0.45).setFill()
            NSRect(x: 1, y: 11, width: 14, height: 4).fill()
            NSRect(x: 11, y: 1, width: 4, height: 9).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
