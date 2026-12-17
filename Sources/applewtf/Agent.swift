import AppKit
import notify

/// What applewtf has changed, so `uninstall` can undo exactly that and nothing else.
enum Changes {
    private static let hiddenKey = "changes.hiddenLiveActivities"
    private static let menuBarKey = "changes.menuBar"

    static var hiddenLiveActivities: [String] {
        get { UserDefaults.standard.stringArray(forKey: hiddenKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: hiddenKey) }
    }

    static var changedMenuBar: Bool {
        get { UserDefaults.standard.bool(forKey: menuBarKey) }
        set { UserDefaults.standard.set(newValue, forKey: menuBarKey) }
    }
}

/// The background process started by the LaunchAgent.
///
/// **Live Activities:** hide the pill of every app that starts using Protection Override.
///
/// **Fallback menu bar icon.** Two facts about MenuBarAgent drive the design:
/// 1. It creates AXVisualSupportAgent's icon as allowed *regardless* of the allowlist, and only
///    applies the allowlist when the entry *changes*. So after the icon is (re)created, the entry
///    has to go allowed → hidden.
/// 2. Right after adding or removing a menu bar item (~25 ms), it records the number of visible
///    items in its own preferences. That's the closest observable signal for "an icon appeared".
///
/// So: while the icon can't exist (screen locked, AXVisualSupportAgent or MenuBarAgent not
/// running) the entry is left at allowed ("armed"). When the icon may come back, the item count
/// is watched briefly; as soon as it rises, one write of hidden removes the icon, roughly 30 ms
/// after it appeared. If it wasn't armed, a 60 ms allowed → hidden pulse does the same.
///
/// **Energy:** entirely event-driven, App Nap left on. It wakes for lock/unlock, wake, app
/// launch/quit, event taps being added/removed, Accessibility grants changing, the two system
/// agents exiting (a kernel process-exit event), and a 15-minute safety check with 5 minutes of
/// tolerance. The only polling is a 10 ms read of the item count for at most a few seconds
/// after one of those events.
final class Agent: NSObject, NSApplicationDelegate {
    static let setupFinishedKey = "agent.setupFinished"

    private let iconOwner = Paths.axVisualSupportAgent
    private var haveUniversalAccess = false
    private var haveControlCenter = false

    /// The allowlist entry is at "allowed" because the icon can't currently exist.
    private var armed = false
    private var agentsDown: Set<String> = []
    private var pulseGeneration = 0
    private var lastClientCount: Int?

    private var iconWatch: DispatchSourceTimer?
    private var iconWatchDeadline = DispatchTime.now()
    private var iconWatchBaseline: Int?
    private var iconWatchActivity: NSObjectProtocol?

    private var pendingChecks: Set<String> = []
    private var exitWatchers: [String: DispatchSourceProcess] = [:]
    private var notifyTokens: [Int32] = []
    private var signalSources: [DispatchSourceSignal] = []
    private var safetyTimer: Timer?

    static func run() -> Never {
        let app = NSApplication.shared
        let agent = Agent()
        app.delegate = agent
        app.setActivationPolicy(.accessory)
        app.run()
        exit(0)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        handleTerminationSignals()

        haveUniversalAccess = Grant.universalAccess.activate()
        haveControlCenter = Grant.controlCenter.activate()
        let missing = Grant.allCases.filter { !($0 == .universalAccess ? haveUniversalAccess : haveControlCenter) }
        if !missing.isEmpty {
            _ = Grant.askForMissing(missing)
            haveUniversalAccess = Grant.universalAccess.activate()
            haveControlCenter = Grant.controlCenter.activate()
        }
        // Lets a waiting `applewtf install` know the permission step is over.
        UserDefaults.standard.set(Date(), forKey: Self.setupFinishedKey)
        Log.write("started (universal access: \(haveUniversalAccess ? "yes" : "no"), control center: \(haveControlCenter ? "yes" : "no"), live activity API: \(LiveActivities.available ? "yes" : "no"))")

        guard haveUniversalAccess || haveControlCenter else {
            Log.write("no permissions granted; exiting. Run `applewtf install` again to retry.")
            exit(0) // clean exit: launchd won't restart us until next login
        }

        observeSystemEvents()
        hideLiveActivities()
        if Self.screenIsLocked { arm() } else { hideIcon(pulse: true, reason: "start") }
        watchForExit(of: Paths.axVisualSupportAgent)
        watchForExit(of: Paths.menuBarAgent)

        let timer = Timer(timeInterval: 15 * 60, repeats: true) { [weak self] _ in self?.safetyCheck() }
        timer.tolerance = 5 * 60 // lets macOS fold this wake-up into others
        RunLoop.main.add(timer, forMode: .default)
        safetyTimer = timer
    }

    // MARK: Live Activities

    private func hideLiveActivities() {
        guard haveUniversalAccess, LiveActivities.available else { return }
        let clients = LiveActivities.currentClients()
        var hidNew = false
        for client in clients where !LiveActivities.isHidden(client.id) {
            LiveActivities.setHidden(client.id, true)
            if !Changes.hiddenLiveActivities.contains(client.id) {
                Changes.hiddenLiveActivities.append(client.id)
            }
            Log.write("hid Live Activity for \(client.name) (\(client.id))")
            hidNew = true
        }
        // AXVisualSupportAgent puts up its icon when a pill gets hidden, or when it goes from no
        // Protection Override apps to some.
        let firstApp = lastClientCount == 0 && !clients.isEmpty
        lastClientCount = clients.count
        if hidNew || firstApp { watchForIcon(seconds: 3) }
    }

    /// New Protection Override apps show up in AXVisualSupportAgent's state a moment after the
    /// triggering event. Checks are coalesced so a burst of events costs one wake-up each.
    private func checkClientsSoon() {
        for delay in [1.5, 5.0] {
            let key = "apps@\(delay)"
            guard !pendingChecks.contains(key) else { continue }
            pendingChecks.insert(key)
            soon(delay) {
                self.pendingChecks.remove(key)
                self.hideLiveActivities()
            }
        }
    }

    // MARK: Menu bar icon

    private var iconCanExist: Bool { !Self.screenIsLocked && agentsDown.isEmpty }

    /// Leaves the entry at "allowed" while the icon can't be on screen, so its next creation
    /// needs only one write.
    private func arm() {
        guard haveControlCenter, !armed else { return }
        pulseGeneration += 1 // cancel any pulse in flight
        if MenuBarAllowlist.setAllowed(true, for: iconOwner) {
            armed = true
            Changes.changedMenuBar = true
        }
    }

    /// Makes sure the icon is hidden. `pulse`: force an allowed → hidden transition even if the
    /// entry already says hidden (for when the icon may be on screen regardless).
    private func hideIcon(pulse: Bool, reason: String) {
        guard haveControlCenter, iconCanExist else { return }
        Changes.changedMenuBar = true
        if armed || MenuBarAllowlist.isAllowed(iconOwner) != false {
            armed = false
            write(allowed: false, reason: reason) // already a transition
        } else if pulse {
            pulseGeneration += 1
            let generation = pulseGeneration
            guard MenuBarAllowlist.setAllowed(true, for: iconOwner) else {
                Log.write("could not write the menu bar allowlist (\(reason))")
                return
            }
            soon(0.06) {
                guard generation == self.pulseGeneration else { return }
                self.write(allowed: false, reason: reason)
            }
        }
    }

    private func write(allowed: Bool, reason: String) {
        if MenuBarAllowlist.setAllowed(allowed, for: iconOwner) {
            if !allowed { Log.write("menu bar icon hidden (\(reason))") }
        } else {
            Log.write("could not write the menu bar allowlist (\(reason))")
        }
    }

    /// Watches MenuBarAgent's visible-item count for `seconds`. If it rises, an icon just
    /// appeared: hide it (one write if armed, a pulse otherwise). If nothing appears and the
    /// entry is still armed, disarm at the end. Overlapping requests extend the same watch.
    private func watchForIcon(seconds: Double) {
        guard haveControlCenter else { return }
        let deadline = DispatchTime.now() + seconds
        if iconWatch != nil {
            if deadline > iconWatchDeadline { iconWatchDeadline = deadline }
            return
        }
        iconWatchDeadline = deadline
        iconWatchBaseline = MenuBarAgentState.visibleItemCount()
        // Opt out of App Nap only while watching, so the 10 ms reads aren't stretched.
        iconWatchActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "applewtf watching for the menu bar icon")

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(3))
        timer.setEventHandler { [weak self] in self?.iconWatchTick() }
        timer.resume()
        iconWatch = timer
    }

    private func iconWatchTick() {
        let count = MenuBarAgentState.visibleItemCount()
        if let count, let baseline = iconWatchBaseline, count > baseline, iconCanExist {
            endIconWatch()
            hideIcon(pulse: true, reason: "icon appeared")
            return
        }
        if let count, count < (iconWatchBaseline ?? .max) { iconWatchBaseline = count }
        if iconWatchBaseline == nil { iconWatchBaseline = count }
        if DispatchTime.now() >= iconWatchDeadline {
            endIconWatch()
            if armed && iconCanExist { hideIcon(pulse: false, reason: "no icon appeared") }
        }
    }

    private func endIconWatch() {
        iconWatch?.cancel()
        iconWatch = nil
        if let activity = iconWatchActivity { ProcessInfo.processInfo.endActivity(activity) }
        iconWatchActivity = nil
    }

    @objc private func screenDidLock(_ note: Notification) {
        endIconWatch()
        arm()
    }

    @objc private func screenDidUnlock(_ note: Notification) {
        watchForIcon(seconds: 1.5)
        checkClientsSoon()
    }

    /// Infrequent backstop for anything the events missed (a lock/unlock notification that
    /// didn't arrive, or another process resetting the allowlist entry).
    private func safetyCheck() {
        if !iconCanExist { arm(); return }
        hideLiveActivities()
        hideIcon(pulse: false, reason: "periodic check")
    }

    // MARK: Events

    private func observeSystemEvents() {
        // `.deliverImmediately`: an accessory app is never "active", and AppKit holds back
        // distributed notifications for inactive apps by default.
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenDidLock(_:)),
                                name: .init("com.apple.screenIsLocked"), object: nil,
                                suspensionBehavior: .deliverImmediately)
        distributed.addObserver(self, selector: #selector(screenDidUnlock(_:)),
                                name: .init("com.apple.screenIsUnlocked"), object: nil,
                                suspensionBehavior: .deliverImmediately)

        let workspace = NSWorkspace.shared.notificationCenter
        // Fast user switching behaves like lock/unlock for AXVisualSupportAgent.
        workspace.addObserver(self, selector: #selector(screenDidLock(_:)),
                              name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenDidUnlock(_:)),
                              name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.watchForIcon(seconds: 3)
            }
        }
        workspace.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let id = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            if let id, id == Paths.axVisualSupportAgent || id == Paths.menuBarAgent { self.agentCameBack(id) }
            self.checkClientsSoon()
        }
        workspace.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            self?.checkClientsSoon() // notices when the last Protection Override app goes away
        }

        // Darwin notifications AXVisualSupportAgent itself listens to for client changes.
        for name in ["com.apple.coregraphics.eventTapAdded",
                     "com.apple.coregraphics.eventTapRemoved",
                     "com.apple.TCC.kTCCServiceAccessibility.authorization.changed"] {
            var token: Int32 = 0
            let status = notify_register_dispatch(name, &token, .main) { [weak self] _ in
                self?.checkClientsSoon()
            }
            if status == NOTIFY_STATUS_OK { notifyTokens.append(token) }
        }
    }

    /// Sleeps on a kernel process-exit event for the agent. While it's gone its icon can't
    /// exist, so the entry is armed until it's back.
    private func watchForExit(of bundleID: String) {
        exitWatchers[bundleID]?.cancel()
        exitWatchers[bundleID] = nil
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
        else { return } // not running; its relaunch arrives as didLaunchApplication

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            source.cancel()
            guard let self else { return }
            self.exitWatchers[bundleID] = nil
            self.agentsDown.insert(bundleID)
            self.arm()
            self.awaitRelaunch(of: bundleID, attempt: 0)
        }
        source.resume()
        exitWatchers[bundleID] = source
    }

    private func awaitRelaunch(of bundleID: String, attempt: Int) {
        guard attempt < 6 else { return } // gave up after ~1 min; didLaunchApplication still covers it
        soon(Double(1 << attempt)) { // 1, 2, 4, 8, 16, 32 s
            if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
                self.awaitRelaunch(of: bundleID, attempt: attempt + 1)
            } else {
                self.agentCameBack(bundleID)
            }
        }
    }

    private func agentCameBack(_ bundleID: String) {
        guard exitWatchers[bundleID] == nil else { return } // already handled
        agentsDown.remove(bundleID)
        watchForExit(of: bundleID)
        watchForIcon(seconds: 5)
        if bundleID == Paths.menuBarAgent {
            // A restarted MenuBarAgent re-adds every item, so the count can rise before the
            // icon does. Follow up once everything has settled.
            soon(4) { self.hideIcon(pulse: true, reason: "MenuBarAgent restarted") }
        }
    }

    // MARK: Helpers

    static var screenIsLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// Runs `work` after a delay, opting out of App Nap just until then so short delays (like the
    /// 60 ms pulse) aren't stretched.
    private func soon(_ seconds: Double, _ work: @escaping () -> Void) {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "applewtf re-applying settings")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            work()
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    /// On SIGTERM/SIGINT (logout, `launchctl bootout`), don't leave the entry at "allowed".
    private func handleTerminationSignals() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                if let self, self.armed, self.haveControlCenter {
                    MenuBarAllowlist.setAllowed(false, for: self.iconOwner)
                }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }
}

/// MenuBarAgent's own bookkeeping, readable without any permission.
enum MenuBarAgentState {
    /// Number of visible items on the right side of the menu bar, which MenuBarAgent records
    /// (for analytics) right after adding or removing one.
    static func visibleItemCount() -> Int? {
        let domain = "com.apple.MenuBarAgent" as CFString
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue("MenuBarAnalytics.lastReportedTrailingItemCount" as CFString, domain) as? Int
    }
}
