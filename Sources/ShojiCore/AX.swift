import AppKit
import ApplicationServices

// MARK: - AXUIElement attribute reads

extension AXUIElement {
    func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(self, name as CFString, &value)
        return err == .success ? value : nil
    }

    func isSettable(_ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        AXUIElementIsAttributeSettable(self, name as CFString, &settable)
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

    private func setAttribute(_ name: String, _ value: CFTypeRef) {
        AXUIElementSetAttributeValue(element, name as CFString, value)
    }

    // MARK: properties

    var title: String? { element.attribute(kAXTitleAttribute) as? String }
    var role: String? { element.attribute(kAXRoleAttribute) as? String }
    var subrole: String? { element.attribute(kAXSubroleAttribute) as? String }

    var isMinimized: Bool {
        (element.attribute(kAXMinimizedAttribute) as? Bool) ?? false
    }

    /// A read from a busy app times out with kAXErrorCannotComplete, so
    /// `.unknown` doesn't mean the window is gone.
    var liveness: WindowLiveness {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) {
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

    func setPosition(_ point: CGPoint) {
        var p = point
        if let value = AXValueCreate(.cgPoint, &p) { setAttribute(kAXPositionAttribute, value) }
    }

    func setSize(_ size: CGSize) {
        var s = size
        if let value = AXValueCreate(.cgSize, &s) { setAttribute(kAXSizeAttribute, value) }
    }

    /// A position write can be clamped by the current size, and vice versa.
    func setFrame(_ rect: CGRect) {
        setPosition(rect.origin)
        setSize(rect.size)
        setPosition(rect.origin)
    }

    // MARK: actions

    func raise() {
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }

    /// Sets `AXFocused` too; many apps don't derive their focused window,
    /// which shoji reads back, from `AXMain`.
    func focus() {
        setAttribute(kAXMainAttribute, kCFBooleanTrue)
        setAttribute(kAXFocusedAttribute, kCFBooleanTrue)
        raise()
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [])
        }
    }

    func close() {
        guard let button = element.attribute(kAXCloseButtonAttribute) else { return }
        AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
    }

    func unminimize() {
        setAttribute(kAXMinimizedAttribute, kCFBooleanFalse)
    }
}

// MARK: - Application-level helpers

/// Overrides the process-wide AX timeout for calls to the app.
private func appElement(for pid: pid_t) -> AXUIElement {
    let element = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(element, 1.0)
    return element
}

/// nil if the list couldn't be read (an AX error or a timeout). The caller
/// must then keep the app's windows.
func windowsOfApp(pid: pid_t) -> [AXWindow]? {
    guard let list = appElement(for: pid).attribute(kAXWindowsAttribute) as? [AXUIElement] else { return nil }
    return list.map { AXWindow(element: $0, pid: pid) }
}

func focusedWindowOfApp(pid: pid_t) -> AXWindow? {
    guard let ref = appElement(for: pid).attribute(kAXFocusedWindowAttribute),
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
        AXUIElementSetMessagingTimeout(window.element, 1.0)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        // It stops at the first timeout, so a busy app only blocks once.
        return AppObserver.windowNotifications.allSatisfy {
            AXObserverAddNotification(observer, window.element, $0 as CFString, refcon) != .cannotComplete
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
