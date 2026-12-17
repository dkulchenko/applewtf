import Foundation

/// Every filesystem location and identifier the tool touches, in one place.
enum Paths {
    static let label = "local.applewtf"
    static let home = NSHomeDirectory()

    // Where `applewtf install` puts things.
    static let installDir = home + "/Library/Application Support/applewtf"
    static let installedBinary = installDir + "/applewtf"
    static let launchAgentPlist = home + "/Library/LaunchAgents/\(label).plist"
    static let logFile = home + "/Library/Logs/applewtf.log"

    // Universal Access preferences: holds the Live Activity opt-out list.
    static let universalAccessDomain = "com.apple.universalaccess"
    static let universalAccessPlist = home + "/Library/Preferences/com.apple.universalaccess.plist"

    // Control Center's group container: holds the menu bar allowlist (`trackedApplications`).
    static let controlCenterPrefsDir =
        home + "/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences"
    static let controlCenterPlist = controlCenterPrefsDir + "/group.com.apple.controlcenter.plist"
    /// CFPreferences accepts an absolute path (minus ".plist") as an application ID.
    static let controlCenterDomain = controlCenterPrefsDir + "/group.com.apple.controlcenter"

    /// The system agent that draws the Protection Override pill and its fallback menu bar icon.
    static let axVisualSupportAgent = "com.apple.accessibility.AXVisualSupportAgent"
    static let menuBarAgent = "com.apple.MenuBarAgent"
}
