import ApplicationServices
import Foundation

// MARK: - Quarantine
//
// Every private symbol, undocumented attribute and undocumented notification
// that shoji uses is in this file.
//
// shoji doesn't call SkyLight or CGS functions. The window server rejects
// the ones that move another app's windows unless the caller is code injected
// into Dock.app, and injecting requires partly disabling SIP.

/// Private HIServices function. Writes the `CGWindowID` of an AX window
/// element to `windowID`.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement,
                                   _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

enum Quarantine {
    /// An undocumented distributed notification, posted when the screen
    /// unlocks.
    static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    /// The `CGWindowID` of an AX window element, or nil if the call fails.
    ///
    /// Chromium-based apps replace the AX element of a window that is still
    /// open; the `CGWindowID` doesn't change. Without the ID, the caller
    /// can't match a new element to a window that it already manages.
    static func windowID(of element: AXUIElement) -> UInt32? {
        var id: CGWindowID = 0
        guard AXTimeouts.check(_AXUIElementGetWindow(element, &id), from: element) == .success, id != 0 else { return nil }
        return id
    }

    /// Undocumented attribute of an app's AX element. While it's true, AppKit
    /// animates every window move and resize made through AX. VoiceOver and
    /// other assistive clients set it.
    private static let enhancedUserInterface = "AXEnhancedUserInterface"

    /// nil if the app didn't answer.
    private static func isEnhancedUserInterfaceEnabled(app: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, enhancedUserInterface as CFString, &value)
        if AXTimeouts.check(result, from: app) == .cannotComplete { return nil }
        return value as? Bool ?? false
    }

    private static func setEnhancedUserInterface(_ enabled: Bool, app: AXUIElement) {
        AXTimeouts.check(AXUIElementSetAttributeValue(app, enhancedUserInterface as CFString,
                                                      enabled ? kCFBooleanTrue : kCFBooleanFalse), from: app)
    }

    /// The attribute's value for each app, and when shoji read it. A read is a
    /// synchronous call to the app, and `withoutWindowMoveAnimation` runs on
    /// every frame change. Only use it while holding `enhancedCacheLock`.
    private static var enhancedCache: [pid_t: (enabled: Bool, readAt: Date)] = [:]
    private static let enhancedCacheLock = NSLock()
    /// How long a cached value is used. If the app's value becomes true in
    /// that time, AppKit animates the frames that shoji sets on its windows.
    private static let enhancedCacheTTL: TimeInterval = 30

    /// Runs `body` with the attribute cleared for the app, then sets it
    /// again, so the frame changes in `body` aren't animated and assistive
    /// clients still read true. If the app doesn't answer, it only runs
    /// `body` if `evenIfBusy` is true.
    static func withoutWindowMoveAnimation(pid: pid_t, evenIfBusy: Bool, _ body: () -> Void) {
        let app = AXUIElementCreateApplication(pid)
        let wasEnabled: Bool
        if let cached = enhancedCacheLock.withLock({ enhancedCache[pid] }), Date().timeIntervalSince(cached.readAt) < enhancedCacheTTL {
            wasEnabled = cached.enabled
        } else {
            guard let enabled = isEnhancedUserInterfaceEnabled(app: app) else {
                if evenIfBusy { body() }
                return
            }
            wasEnabled = enabled
            enhancedCacheLock.withLock { enhancedCache[pid] = (wasEnabled, Date()) }
        }
        guard wasEnabled else {
            body()
            return
        }
        setEnhancedUserInterface(false, app: app)
        body()
        setEnhancedUserInterface(true, app: app)
    }
}
