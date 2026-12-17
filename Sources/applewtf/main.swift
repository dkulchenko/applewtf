import Foundation

let usage = """
applewtf: hide macOS's Protection Override Live Activity pills and the menu bar icon
AXVisualSupportAgent leaves behind.

USAGE: applewtf <command>

  install            Copy applewtf to ~/Library/Application Support/applewtf and start it at
                     login. On first start it asks for the two permissions it needs.
                     Run it again any time to re-ask for a missing permission.
  status             Show permissions, the agent, and what's hidden.
  uninstall          Undo applewtf's changes, then remove it.
  uninstall --keep-changes
                     Remove applewtf but leave things hidden.
"""

func installCommand() -> Int32 {
    guard let me = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
        print("error: can't find my own executable")
        return 1
    }
    let fm = FileManager.default
    LaunchAgent.stop()
    do {
        if !Grant.samePath(me, URL(fileURLWithPath: Paths.installedBinary)) {
            try fm.createDirectory(atPath: Paths.installDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: Paths.installedBinary) { try fm.removeItem(atPath: Paths.installedBinary) }
            try fm.copyItem(atPath: me.path, toPath: Paths.installedBinary)
        }
        try LaunchAgent.writePlist()
    } catch {
        print("error: \(error.localizedDescription)")
        return 1
    }
    let label = Paths.label as CFString
    let finished = Agent.setupFinishedKey as CFString
    CFPreferencesSetAppValue(finished, nil, label)
    CFPreferencesAppSynchronize(label)

    guard LaunchAgent.start() else {
        print("error: launchctl couldn't start \(Paths.launchAgentPlist)")
        return 1
    }
    print("""
    Installed \(Paths.installedBinary)
    LaunchAgent: \(Paths.launchAgentPlist)
    Log: \(Paths.logFile)

    Starting applewtf. If it still needs permissions, it's asking for them on screen now:
    pick the highlighted item in each file picker and click Grant Access.
    """)

    // Wait (up to 5 minutes) for the agent to finish its permission step, then report.
    for _ in 0..<600 {
        CFPreferencesAppSynchronize(label)
        if CFPreferencesCopyAppValue(finished, label) != nil { break }
        usleep(500_000)
    }
    let ua = Grant.universalAccess.activate()
    let cc = Grant.controlCenter.activate()
    print("")
    print("Universal Access permission:  \(ua ? "granted" : "missing")")
    print("Control Center permission:    \(cc ? "granted" : "missing")")
    if ua && cc {
        print("All set. applewtf will start automatically at login.")
    } else {
        print("Run `applewtf install` again to retry the missing permission.")
    }
    return ua && cc ? 0 : 1
}

func statusCommand() -> Int32 {
    let ua = Grant.universalAccess.activate()
    let cc = Grant.controlCenter.activate()
    let agent: String = if let pid = LaunchAgent.runningPID {
        "running (pid \(pid))"
    } else if LaunchAgent.isInstalled {
        "installed, not running"
    } else {
        "not installed"
    }
    print("Agent:                   \(agent)")
    print("Universal Access grant:  \(ua ? "yes" : "no (run `applewtf install` again)")")
    print("Control Center grant:    \(cc ? "yes" : "no (run `applewtf install` again)")")

    let allowed = MenuBarAllowlist.isAllowed(Paths.axVisualSupportAgent)
    let icon = switch allowed {
    case false?: "hidden (allowlist entry is off)"
    case true?: "allowed (allowlist entry is on)"
    case nil: "allowed (no allowlist entry)"
    }
    print("Fallback menu bar icon:  \(icon)")

    guard LiveActivities.available else {
        print("Live Activities:         private API not found on this macOS")
        return 0
    }
    let clients = LiveActivities.currentClients()
    print("Live Activities:         \(clients.isEmpty ? "no apps using Protection Override right now" : "")")
    for client in clients.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
        let state = LiveActivities.isHidden(client.id) ? "hidden " : "VISIBLE"
        print("  [\(state)] \(client.name) (\(client.id))")
    }
    let hiddenByUs = Changes.hiddenLiveActivities
    if !hiddenByUs.isEmpty { print("Hidden by applewtf:      \(hiddenByUs.joined(separator: ", "))") }
    return 0
}

func uninstallCommand(keepChanges: Bool) -> Int32 {
    LaunchAgent.stop()

    if !keepChanges {
        let ua = Grant.universalAccess.activate()
        let cc = Grant.controlCenter.activate()

        let hidden = Changes.hiddenLiveActivities
        if !hidden.isEmpty {
            if ua && LiveActivities.available {
                hidden.forEach { LiveActivities.setHidden($0, false) }
                print("Un-hid Live Activities that applewtf hid: \(hidden.joined(separator: ", "))")
            } else {
                print("Couldn't un-hide Live Activities (no Universal Access grant): \(hidden.joined(separator: ", "))")
            }
        }
        if Changes.changedMenuBar {
            if cc, MenuBarAllowlist.setAllowed(true, for: Paths.axVisualSupportAgent) {
                MenuBarAllowlist.setStatusItemVisible(nil, for: Paths.axVisualSupportAgent)
                print("Allowed AXVisualSupportAgent's menu bar icon again.")
            } else {
                print("Couldn't restore the menu bar allowlist (no Control Center grant).")
            }
        }
    }

    let fm = FileManager.default
    for path in [Paths.launchAgentPlist, Paths.installDir, Paths.logFile] where fm.fileExists(atPath: path) {
        try? fm.removeItem(atPath: path)
        print("Removed \(path)")
    }
    UserDefaults.standard.removePersistentDomain(forName: Paths.label)
    print("applewtf is uninstalled.")
    return 0
}

setvbuf(stdout, nil, _IOLBF, 0) // show progress promptly even when piped
let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "agent":
    Agent.run()
case "install":
    exit(installCommand())
case "status":
    exit(statusCommand())
case "uninstall":
    exit(uninstallCommand(keepChanges: args.contains("--keep-changes")))
case nil, "help", "-h", "--help":
    print(usage)
default:
    print(usage)
    exit(2)
}
