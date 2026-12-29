import AppKit
import ApplicationServices

// MARK: - Timeouts

/// The apps that didn't answer an AX call in time.
enum AXTimeouts {
    /// In seconds. Chrome takes about 20 ms to resize a window.
    static let whileRunning: Float = 0.1
    /// `restore` can't put a window back if its app doesn't answer.
    static let atStartup: Float = 1
    static let inBackground: Float = 1

    /// On the system-wide element, this sets the timeout of every AX call in the
    /// process, except calls to an element that has its own timeout.
    static func set(_ seconds: Float) {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), seconds)
    }

    private static let lock = NSLock()
    private static var pids: Set<pid_t> = []
    private static let unrecordedKey = "shoji.unrecorded"

    /// Runs calls that the main thread doesn't wait for. A timeout in one doesn't
    /// make the app busy.
    static func unrecorded<T>(_ calls: () -> T) -> T {
        Thread.current.threadDictionary[unrecordedKey] = true
        defer { Thread.current.threadDictionary[unrecordedKey] = nil }
        return calls()
    }

    @discardableResult
    static func check(_ result: AXError, from element: AXUIElement) -> AXError {
        guard result == .cannotComplete, Thread.current.threadDictionary[unrecordedKey] == nil else { return result }
        var pid: pid_t = 0
        if AXUIElementGetPid(element, &pid) == .success { lock.withLock { _ = pids.insert(pid) } }
        return result
    }

    /// The apps since the last call.
    static func take() -> Set<pid_t> {
        lock.withLock {
            defer { pids.removeAll() }
            return pids
        }
    }
}

// MARK: - AXUIElement attribute reads

extension AXUIElement {
    func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXTimeouts.check(AXUIElementCopyAttributeValue(self, name as CFString, &value), from: self)
        return err == .success ? value : nil
    }

    func isSettable(_ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        AXTimeouts.check(AXUIElementIsAttributeSettable(self, name as CFString, &settable), from: self)
        return settable.boolValue
    }
}

// MARK: - AXWindow: a value wrapper around one accessibility window element.

struct AXWindow: Hashable {
    let element: AXUIElement
    let pid: pid_t

    static func == (lhs: AXWindow, rhs: AXWindow) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }

    // The writes and actions return false if the app didn't answer.

    private func setAttribute(_ name: String, _ value: CFTypeRef) -> Bool {
        AXTimeouts.check(AXUIElementSetAttributeValue(element, name as CFString, value), from: element)
            != .cannotComplete
    }

    // MARK: properties

    var title: String? { element.attribute(kAXTitleAttribute) as? String }
    var role: String? { element.attribute(kAXRoleAttribute) as? String }
    var subrole: String? { element.attribute(kAXSubroleAttribute) as? String }

    /// nil if the app didn't answer.
    var isMinimized: Bool? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &value)
        if AXTimeouts.check(result, from: element) == .cannotComplete { return nil }
        return value as? Bool ?? false
    }

    /// nil if the app didn't answer.
    var nativeFullscreen: NativeFullscreen? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, "AXFullScreen" as CFString, &value)
        if AXTimeouts.check(result, from: element) == .cannotComplete { return nil }
        guard value as? Bool == true else { return .off }
        return frame.map { .on($0) }
    }

    /// A read from a busy app times out with kAXErrorCannotComplete, so
    /// `.unknown` doesn't mean the window is gone.
    var liveness: WindowLiveness {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value)
        switch AXTimeouts.check(result, from: element) {
        case .success: return .alive
        case .invalidUIElement: return .dead
        default: return .unknown
        }
    }

    var isStandard: Bool {
        role == kAXWindowRole && subrole == kAXStandardWindowSubrole
    }

    var isResizable: Bool { element.isSettable(kAXSizeAttribute) }

    /// Popups usually don't allow writes to AXMain or AXFocused. In Chrome,
    /// writing them anyway focuses the main browser window, not the popup.
    var isTransientPopup: Bool {
        guard role == kAXWindowRole, subrole != kAXStandardWindowSubrole else { return false }
        return !element.isSettable(kAXMainAttribute) && !isResizable && element.attribute(kAXCloseButtonAttribute) == nil
    }

    var position: CGPoint? {
        guard let value = element.attribute(kAXPositionAttribute) else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    var size: CGSize? {
        guard let value = element.attribute(kAXSizeAttribute) else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    var frame: CGRect? {
        guard let p = position, let s = size else { return nil }
        return CGRect(origin: p, size: s)
    }

    @discardableResult
    func setPosition(_ point: CGPoint) -> Bool {
        var p = point
        guard let value = AXValueCreate(.cgPoint, &p) else { return true }
        return setAttribute(kAXPositionAttribute, value)
    }

    @discardableResult
    func setSize(_ size: CGSize) -> Bool {
        var s = size
        guard let value = AXValueCreate(.cgSize, &s) else { return true }
        return setAttribute(kAXSizeAttribute, value)
    }

    /// A position write can be clamped by the current size, and vice versa.
    func setFrame(_ rect: CGRect) -> Bool {
        setPosition(rect.origin) && setSize(rect.size) && setPosition(rect.origin)
    }

    // MARK: actions

    @discardableResult
    func raise() -> Bool {
        AXTimeouts.check(AXUIElementPerformAction(element, kAXRaiseAction as CFString), from: element)
            != .cannotComplete
    }

    /// Sets `AXFocused` too; many apps don't derive their focused window,
    /// which shoji reads back, from `AXMain`.
    func focus() {
        _ = setAttribute(kAXMainAttribute, kCFBooleanTrue) && setAttribute(kAXFocusedAttribute, kCFBooleanTrue)
            && raise()
        activateApp()
    }

    func activateApp() {
        NSRunningApplication(processIdentifier: pid)?.activate(options: [])
    }

    /// Returns false if the app didn't answer, and then it hasn't pressed the
    /// button. A press can time out while the app asks to save a document.
    func close() -> Bool {
        var button: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &button)
        if let button { AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) }
        return result != .cannotComplete
    }

    func unminimize() {
        _ = setAttribute(kAXMinimizedAttribute, kCFBooleanFalse)
    }
}

// MARK: - Application-level helpers

extension AXTimeouts {
    /// Makes calls to the window with `inBackground` as the timeout. It uses the
    /// element in `list`, because a timeout set on `window.element` would also
    /// apply to the main thread's calls.
    static func patiently<T>(_ window: AXWindow, in list: [AXWindow], _ calls: (AXWindow) -> T) -> T {
        guard let listed = list.first(where: { $0 == window }) else { return calls(window) }
        AXUIElementSetMessagingTimeout(listed.element, inBackground)
        // 0 means the process-wide timeout.
        defer { AXUIElementSetMessagingTimeout(listed.element, 0) }
        return calls(listed)
    }
}

/// nil if the list couldn't be read (an AX error or a timeout). The caller
/// must then keep the app's windows.
func windowsOfApp(pid: pid_t, timeout: Float? = nil) -> [AXWindow]? {
    let app = AXUIElementCreateApplication(pid)
    if let timeout { AXUIElementSetMessagingTimeout(app, timeout) }
    guard let list = app.attribute(kAXWindowsAttribute) as? [AXUIElement] else { return nil }
    return list.map { AXWindow(element: $0, pid: pid) }
}

func focusedWindowOfApp(pid: pid_t) -> AXWindow? {
    guard let ref = AXUIElementCreateApplication(pid).attribute(kAXFocusedWindowAttribute),
          CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
    return AXWindow(element: ref as! AXUIElement, pid: pid)
}

// MARK: - AX events and AppObserver

enum WindowLiveness {
    case alive, dead, unknown
}

enum AXEvent {
    case windowCreated(AXWindow)
    case windowDestroyed(AXUIElement, pid_t)
    case focusChanged(pid_t)
    /// shoji gets activation from NSWorkspace, not AX; only `SimBackend` sends
    /// this case.
    case appActivated(pid_t)
    case titleChanged(AXWindow)
    case windowMovedOrResized(AXWindow)
    case minimizeChanged(AXWindow)
}

protocol WindowObserver: AnyObject {
    /// Whether the app accepted the registration for window-created and
    /// focus-changed notifications.
    var observesApp: Bool { get }
    /// Returns false if the app didn't answer. Its events for the window can
    /// then be missing until a later call returns true.
    func watch(window: AXWindow) -> Bool
    func unwatch(window: AXWindow)
}

final class AppObserver: WindowObserver {
    let pid: pid_t
    private let observer: AXObserver
    private let appElement: AXUIElement
    private let handler: (AXEvent) -> Void
    private(set) var observesApp = false

    private static let windowNotifications: [String] = [
        kAXUIElementDestroyedNotification,
        kAXTitleChangedNotification,
        kAXWindowMovedNotification,
        kAXWindowResizedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
    ]

    init?(pid: pid_t, handler: @escaping (AXEvent) -> Void) {
        self.pid = pid
        self.handler = handler
        self.appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AXTimeouts.inBackground)

        var obs: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let me = Unmanaged<AppObserver>.fromOpaque(refcon).takeUnretainedValue()
            me.handle(notification as String, element: element)
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return nil }
        observer = obs
    }

    /// Registers for the app's notifications and sets `observesApp`. Returns
    /// false if the app didn't answer, as when it's still launching; call it
    /// again then. It blocks until the app answers or the AX timeout.
    func register() -> Bool {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let results = [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification].map {
            AXObserverAddNotification(observer, appElement, $0 as CFString, refcon)
        }
        observesApp = results.allSatisfy { $0 == .success || $0 == .notificationAlreadyRegistered }
        return !results.contains(.cannotComplete)
    }

    /// Starts calling `handler`, on the main thread.
    func listen() {
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    func watch(window: AXWindow) -> Bool {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        // It stops at the first timeout, so a busy app only blocks once.
        return AppObserver.windowNotifications.allSatisfy {
            AXTimeouts.check(AXObserverAddNotification(observer, window.element, $0 as CFString, refcon),
                             from: window.element) != .cannotComplete
        }
    }

    func unwatch(window: AXWindow) {
        for name in AppObserver.windowNotifications {
            AXObserverRemoveNotification(observer, window.element, name as CFString)
        }
    }

    private func handle(_ notification: String, element: AXUIElement) {
        let window = AXWindow(element: element, pid: pid)
        switch notification {
        case kAXWindowCreatedNotification:
            handler(.windowCreated(window))
        case kAXUIElementDestroyedNotification:
            handler(.windowDestroyed(element, pid))
        case kAXFocusedWindowChangedNotification:
            handler(.focusChanged(pid))
        case kAXTitleChangedNotification:
            handler(.titleChanged(window))
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            handler(.windowMovedOrResized(window))
        case kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification:
            handler(.minimizeChanged(window))
        default:
            break
        }
    }

    deinit {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }
}
