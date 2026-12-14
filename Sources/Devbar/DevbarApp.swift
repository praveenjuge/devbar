import AppKit

/// Plain AppKit entry point: the app is a status item plus the Worktrees,
/// Skills, and Settings windows, all AppKit-owned. SwiftUI's Settings scene only opens through
/// SettingsLink/openSettings, which a status-item NSMenu can't reach.
@main
enum DevbarApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var statusMenu: StatusMenu?
    private var store = UsageStore()
    private var refreshTimer: Timer?
    private let updater = UpdateController()
    private lazy var worktreesWindow = WorktreesWindow()
    private lazy var skillsWindow = SkillsWindow()
    private lazy var settingsWindow = SettingsWindow(updater: UpdateController.isAvailable ? updater : nil)

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = Self.mainMenu()

        if CommandLine.arguments.contains("--dump-usage") {
            Task {
                await store.refresh(userInitiated: true)
                print(Dump.json(store: store))
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--dump-ports") {
            Task {
                let ports = await PortScanner.scan(hidden: Set(SettingsStore.hiddenProcesses))
                print(Dump.json(ports: ports))
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--dump-vpns") {
            Task {
                print(Dump.json(vpns: await VPNScanner.scan()))
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--dump-camera") {
            Task {
                print(Dump.json(camera: await CameraAccess.scan()))
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--dump-worktrees") {
            Task {
                print(Dump.json(worktrees: await WorktreeScanner.scan()))
                NSApp.terminate(nil)
            }
            return
        }
        if CommandLine.arguments.contains("--dump-skills") {
            Task {
                print(Dump.json(skills: await SkillScanner.scan()))
                NSApp.terminate(nil)
            }
            return
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageOnly
        statusItem = item
        updateIcon(caffeinated: false)

        let statusMenu = StatusMenu(
            store: store,
            updater: UpdateController.isAvailable ? updater : nil,
            onCaffeinateChange: { [weak self] in self?.updateIcon(caffeinated: $0) },
            onWorktrees: { [weak self] in self?.worktreesWindow.show() },
            onSkills: { [weak self] in self?.skillsWindow.show() },
            onSettings: { [weak self] in self?.settingsWindow.show() },
            onQuit: { NSApp.terminate(nil) }
        )
        self.statusMenu = statusMenu
        item.menu = statusMenu.menu
        updater.onChange = { [weak statusMenu] in statusMenu?.updateUpdateItem() }
        updater.start()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: UsageStore.refreshInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { await self.store.refresh(userInitiated: false) }
        }
        Task { await store.refresh(userInitiated: false) }
    }

    /// Accessory apps show no menu bar, but its key equivalents still work
    /// while a window is key (⌘W closes it, ⌘A selects every row in a list,
    /// ⌘V pastes into a text field).
    private static func mainMenu() -> NSMenu {
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "Quit Devbar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        let editMenu = NSMenu(title: "Edit")
        // So text fields, such as the Skills search, can cut, copy, and paste.
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = editMenu
        let main = NSMenu()
        main.addItem(appItem)
        main.addItem(editItem)
        return main
    }

    /// A steaming cup replaces the pie chart while Caffeinate is on.
    private func updateIcon(caffeinated: Bool) {
        statusItem?.button?.image = NSImage(
            systemSymbolName: caffeinated ? "cup.and.heat.waves.fill" : "chart.pie.fill",
            accessibilityDescription: caffeinated ? "Devbar, Caffeinate on" : "Devbar"
        )
    }
}

/// Headless JSON dump of the same pipeline the menu bar uses.
/// Used for testing; snapshots never contain tokens.
@MainActor
enum Dump {
    static func json(store: UsageStore) -> String {
        var root: [String: Any] = [:]
        for id in ProviderID.allCases {
            guard let snap = store.snapshot(for: id) else { continue }
            var entry: [String: Any] = [
                "plan": snap.plan as Any,
                "account": snap.account.map(StatusMenu.masked) as Any,
                "session": window(snap.session),
                "weekly": window(snap.weekly),
                "state": stateName(snap.state),
                "message": snap.state.message as Any,
            ]
            if snap.extraRows.isEmpty == false {
                entry["extra"] = snap.extraRows.map { [($0.label): window($0.window)] }
            }
            root[id.rawValue] = entry
        }
        let data = (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    static func json(ports: [ListeningPort]) -> String {
        let rows: [[String: Any]] = ports.map {
            ["port": $0.port, "pid": $0.pid, "process": $0.process, "directory": $0.directory]
        }
        let data = (try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    static func json(vpns: [ConnectedVPN]) -> String {
        let rows: [[String: Any]] = vpns.map {
            ["id": $0.id, "name": $0.name, "kind": $0.kind as Any]
        }
        let data = (try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    static func json(worktrees: [Worktree]) -> String {
        let rows: [[String: Any]] = worktrees.sorted { $0.path < $1.path }.map {
            [
                "path": $0.path, "repository": $0.repository, "branch": $0.branch as Any,
                "locked": $0.isLocked, "missing": $0.isMissing, "changes": $0.hasChanges, "changed_files": $0.changedFiles, "merged": $0.isMerged,
                "last_active": ISO8601DateFormatter().string(from: $0.lastActive), "stale": $0.isStale,
            ]
        }
        let data = (try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    static func json(skills: [Skill]) -> String {
        let rows: [[String: Any]] = skills.sorted { ($0.name, $0.path) < ($1.name, $1.path) }.map { skill in
            let copies: Any = switch skill.copies {
            case .none: NSNull()
            case .same(let paths): ["same": true, "paths": paths]
            case .different(let paths): ["same": false, "paths": paths]
            }
            return [
                "name": skill.name, "path": skill.path, "links": skill.links, "location": skill.location,
                "source": skill.source.title as Any, "agents": skill.agents.map(\.rawValue),
                "lines": skill.lines, "tokens": skill.tokens,
                "listing_tokens": Dictionary(uniqueKeysWithValues: skill.agents.map { ($0.rawValue, skill.listingTokens(for: $0)) }),
                "issues": skill.issues, "long": skill.isLong, "broken_link": skill.isBrokenLink,
                "copies": copies, "loaded_twice_by": skill.loadedTwiceBy.map(\.rawValue),
            ]
        }
        let data = (try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    static func json(camera: CameraAccess.Scan) -> String {
        let root: Any = switch camera {
        case .needsFullDiskAccess: ["error": "needs_full_disk_access"]
        case .failed: ["error": "failed"]
        case .apps(let apps): apps.map { app -> [String: Any] in
            let status = switch app.status {
            case .allowed: "allowed"
            case .denied: "denied"
            case .asksNextTime: "asks_next_time"
            }
            return ["bundle_id": app.bundleID, "name": app.name, "status": status]
        }
        }
        let data = (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    private static func window(_ w: UsageWindow) -> [String: Any] {
        var d: [String: Any] = [:]
        if let u = w.usedPercent { d["used_percent"] = u }
        if let r = w.remainingPercent { d["remaining_percent"] = r }
        if let t = w.resetsAt { d["resets_at"] = ISO8601DateFormatter().string(from: t) }
        return d
    }

    private static func stateName(_ s: ProviderState) -> String {
        switch s {
        case .ok: "ok"
        case .loggedOut: "logged_out"
        case .expired: "expired"
        case .keychainDenied: "keychain_denied"
        case .error: "error"
        case .transient: "transient"
        }
    }
}
