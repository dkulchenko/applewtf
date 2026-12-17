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
/// It's entirely event-driven and spends its life asleep in the run loop, App Nap allowed:
/// no polling, no file watchers on the busy preference files. It wakes only for
/// - screen lock / unlock, wake, and fast-user-switch return,
/// - an app launching, an event tap being added, or an Accessibility grant changing (the same
///   signals AXVisualSupportAgent itself uses to notice new Protection Override apps),
/// - AXVisualSupportAgent or MenuBarAgent exiting (a kernel process-exit event, not a poll),
/// - a 15-minute safety check with generous timer tolerance.
///
/// Live Activities: hide the pill of every app that starts using Protection Override.
///
/// Menu bar icon: MenuBarAgent acts on `isAllowed: false` when the value *changes*, so an icon
/// that's already on screen (or re-created after login, wake, or an agent restart) is removed
/// by pulsing the entry true → false. While the screen is locked the entry is left at true, so
/// unlocking needs just one write back to false.
final class Agent: NSObject, NSApplicationDelegate {
    static let setupFinishedKey = "agent.setupFinished"

    private let iconOwner = Paths.axVisualSupportAgent
    private var haveUniversalAccess = false
    private var haveControlCenter = false
    private var allowedWhileLocked = false
    private var pulseGeneration = 0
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
        hideMenuBarIcon(pulse: true, reason: "start")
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
        var hidNew = false
        for client in LiveActivities.currentClients() where !LiveActivities.isHidden(client.id) {
            LiveActivities.setHidden(client.id, true)
            if !Changes.hiddenLiveActivities.contains(client.id) {
                Changes.hiddenLiveActivities.append(client.id)
            }
            Log.write("hid Live Activity for \(client.name) (\(client.id))")
            hidNew = true
        }
        // Hiding a pill makes AXVisualSupportAgent put up its fallback icon shortly afterwards.
        if hidNew { soon(2) { self.hideMenuBarIcon(pulse: true, reason: "after hiding a Live Activity") } }
    }

    /// New Protection Override apps show up in AXVisualSupportAgent's state a moment after the
    /// triggering event. Checks are coalesced so a burst of events costs one wake-up each.
    private func checkForNewApps() {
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

    private func hideMenuBarIcon(pulse: Bool, reason: String) {
        guard haveControlCenter, !Self.screenIsLocked else { return }
        Changes.changedMenuBar = true
        MenuBarAllowlist.setStatusItemVisible(false, for: iconOwner)

        if allowedWhileLocked {
            allowedWhileLocked = false
            write(allowed: false, reason: "\(reason) (back from lock)")
            return
        }
        if MenuBarAllowlist.isAllowed(iconOwner) != false {
            // Anything other than an explicit false: a single write is already a transition.
            write(allowed: false, reason: reason)
        } else if pulse {
            pulseGeneration += 1
            let generation = pulseGeneration
            guard MenuBarAllowlist.setAllowed(true, for: iconOwner) else {
                Log.write("could not write the menu bar allowlist (\(reason))")
                return
            }
            soon(0.35) {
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

    @objc private func screenDidLock(_ note: Notification) {
        guard haveControlCenter, !allowedWhileLocked else { return }
        pulseGeneration += 1 // cancel any pending pulse
        if MenuBarAllowlist.setAllowed(true, for: iconOwner) { allowedWhileLocked = true }
    }

    @objc private func screenDidUnlock(_ note: Notification) {
        soon(0.3) { self.hideMenuBarIcon(pulse: false, reason: "unlock") }
        checkForNewApps()
    }

    /// Infrequent backstop for anything the events missed (e.g. a lock/unlock notification
    /// that didn't arrive, or another process resetting the allowlist entry).
    private func safetyCheck() {
        if Self.screenIsLocked {
            screenDidLock(Notification(name: .init("safetyCheck")))
            return
        }
        hideLiveActivities()
        hideMenuBarIcon(pulse: allowedWhileLocked, reason: "periodic check")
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
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.soon(1) { self?.hideMenuBarIcon(pulse: true, reason: "wake") }
            }
        }
        workspace.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let id = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            if let id, id == Paths.axVisualSupportAgent || id == Paths.menuBarAgent {
                self.watchForExit(of: id)
                self.soon(1.5) { self.hideMenuBarIcon(pulse: true, reason: "\(id) launched") }
            }
            self.checkForNewApps()
        }

        // Darwin notifications AXVisualSupportAgent itself listens to for new clients.
        for name in ["com.apple.coregraphics.eventTapAdded",
                     "com.apple.TCC.kTCCServiceAccessibility.authorization.changed"] {
            var token: Int32 = 0
            let status = notify_register_dispatch(name, &token, .main) { [weak self] _ in
                self?.checkForNewApps()
            }
            if status == NOTIFY_STATUS_OK { notifyTokens.append(token) }
        }
    }

    /// Sleeps on a kernel process-exit event for the agent; when it exits, waits for launchd to
    /// bring it back, then re-applies (the restarted agent re-creates its icon).
    private func watchForExit(of bundleID: String) {
        exitWatchers[bundleID]?.cancel()
        exitWatchers[bundleID] = nil
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
        else { return } // not running; its relaunch arrives as didLaunchApplication

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            source.cancel()
            self?.exitWatchers[bundleID] = nil
            self?.awaitRelaunch(of: bundleID, attempt: 0)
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
                self.watchForExit(of: bundleID)
                self.soon(1.5) { self.hideMenuBarIcon(pulse: true, reason: "\(bundleID) restarted") }
            }
        }
    }

    // MARK: Helpers

    static var screenIsLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// Runs `work` after a short delay. App Nap is allowed the rest of the time, so the process
    /// opts out of it only for these brief moments, keeping the delays (e.g. the 0.35 s pulse)
    /// from being stretched while the icon is briefly allowed.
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
                if let self, self.allowedWhileLocked, self.haveControlCenter {
                    MenuBarAllowlist.setAllowed(false, for: self.iconOwner)
                }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }
}
