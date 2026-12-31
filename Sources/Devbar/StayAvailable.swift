import AppKit

/// Keeps Microsoft Teams from switching to Away. Teams does that when the Mac
/// has had no input for a few minutes, or when the screen locks. Power
/// assertions don't count as input, so while on this also posts a mouse move
/// to where the pointer already is. macOS only counts that from apps allowed
/// in its Accessibility list, called System & App Protection Override since
/// macOS 27.3.
@MainActor
final class StayAvailable {
    private static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
    /// Well inside the five minutes Teams waits.
    private static let idleLimit: TimeInterval = 60

    private var timer: Timer?
    private var activity: NSObjectProtocol?

    var isOn: Bool { timer != nil }

    /// AXIsProcessTrusted() is also true when macOS 27.3 lets Devbar control
    /// only chosen apps, which isn't enough to post events, so ask about all
    /// apps there. CGPreflightPostEventAccess() misses a grant made while
    /// Devbar runs.
    var hasAccess: Bool {
        guard #available(macOS 27.3, *),
              let target = Self.accessibilityConstant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let allApps = Self.accessibilityConstant("kAXTrustedCheckTargetAllApplications")
        else { return AXIsProcessTrusted() }
        return AXIsProcessTrustedWithOptions([target: allApps] as CFDictionary)
    }

    /// Looked up by name because releases build with an SDK older than 27.3.
    private static func accessibilityConstant(_ name: String) -> CFString? {
        let anyLibrary = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        return dlsym(anyLibrary, name)?.load(as: CFString.self)
    }

    func toggle() {
        if let timer {
            timer.invalidate()
            self.timer = nil
            setKeepsDisplayOn(false)
        } else if hasAccess || requestAccess() {
            start()
        }
    }

    /// Returns false if the user cancels. macOS 27.3 no longer shows a prompt,
    /// so explain the steps; the request still lists Devbar under the + button.
    private func requestAccess() -> Bool {
        if #available(macOS 27.3, *) {
            let alert = NSAlert()
            alert.messageText = "Allow Devbar to keep you available in Teams"
            alert.informativeText = """
                Teams shows you as Away when the mouse and keyboard are idle. To prevent that, Devbar sends macOS a mouse move that leaves the pointer in place, which needs System & App Protection Override.

                In System Settings, click +, choose Devbar, then click Override System Protections. Choose Apps isn’t enough.

                macOS then asks you to OK several warnings, because this permission lets an app control your Mac and read your data. Devbar uses it only for the mouse move.
                """
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            NSWorkspace.shared.open(Self.settingsURL)
        }
        // The literal is kAXTrustedCheckOptionPrompt, a global Swift 6 won't let us read.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        return true
    }

    private func start() {
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Common modes, so it keeps running while a menu is open.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func tick() {
        // Teams shows Away on a locked Mac whatever the idle time, so let the
        // display sleep then, and never wake one the user put to sleep.
        let canStayAvailable = hasAccess && !Self.isLocked && CGDisplayIsAsleep(CGMainDisplayID()) == 0
        setKeepsDisplayOn(canStayAvailable)
        guard canStayAvailable, Self.idleTime >= Self.idleLimit, let pointer = CGEvent(source: nil)?.location else { return }
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pointer, mouseButton: .left)?
            .post(tap: .cghidEventTap)
    }

    /// Also keeps App Nap from delaying the timer.
    private func setKeepsDisplayOn(_ keepsOn: Bool) {
        if keepsOn, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .idleDisplaySleepDisabled],
                reason: "Devbar Stay Available in Teams"
            )
        } else if !keepsOn, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private static var idleTime: TimeInterval {
        // ~0 is kCGAnyInputEventType, which Swift doesn't import.
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private static var isLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}
