import AppKit

/// One of the two protected locations applewtf needs, granted by the user picking it in an
/// open panel. The selection is saved as a security-scoped bookmark so later runs (the agent
/// after a reboot, or the CLI for `status` / `uninstall`) can reuse it without asking again.
enum Grant: String, CaseIterable {
    /// Write access to com.apple.universalaccess.plist (the Live Activity opt-out list).
    case universalAccess
    /// Read/write access to Control Center's Preferences folder (the menu bar allowlist).
    case controlCenter

    var target: URL {
        switch self {
        case .universalAccess: URL(fileURLWithPath: Paths.universalAccessPlist, isDirectory: false)
        case .controlCenter: URL(fileURLWithPath: Paths.controlCenterPrefsDir, isDirectory: true)
        }
    }

    var summary: String {
        switch self {
        case .universalAccess: "Universal Access settings (to hide Live Activity pills)"
        case .controlCenter: "Control Center settings (to hide the leftover menu bar icon)"
        }
    }

    private var panelMessage: String {
        switch self {
        case .universalAccess:
            "Select “com.apple.universalaccess.plist” and click Grant Access. "
                + "Tip: type “com.apple.univ” to jump to it."
        case .controlCenter:
            "Select the “Preferences” folder and click Grant Access."
        }
    }

    private var defaultsKey: String { "grant.\(rawValue)" }

    /// Scoped URLs we've started accessing. Kept for the life of the process.
    private static var active: [Grant: URL] = [:]

    // MARK: Checking

    /// Re-activates a previously saved grant. Never shows UI, and only touches the protected
    /// path after the saved grant has been activated.
    @discardableResult
    func activate() -> Bool {
        if Grant.active[self] != nil { return probe() }
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return false }

        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data,
                                 options: [.withSecurityScope, .withoutUI],
                                 relativeTo: nil,
                                 bookmarkDataIsStale: &stale),
              Grant.samePath(url, target),
              url.startAccessingSecurityScopedResource()
        else { return false }

        guard probe() else {
            url.stopAccessingSecurityScopedResource()
            return false
        }
        Grant.active[self] = url
        if stale { save(url) }
        return true
    }

    /// Confirms access by opening the settings file read-write (nothing is written).
    private func probe() -> Bool {
        let path = self == .universalAccess ? Paths.universalAccessPlist : Paths.controlCenterPlist
        let fd = open(path, O_RDWR)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    // MARK: Asking

    /// Shows the open panel for this grant. Returns true if access works afterwards.
    func request() -> Bool {
        let panel = NSOpenPanel()
        let filter = OnlyTarget(target: target)
        panel.delegate = filter
        panel.canChooseFiles = self == .universalAccess
        panel.canChooseDirectories = self == .controlCenter
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = target.deletingLastPathComponent()
        panel.title = "applewtf: \(summary)"
        panel.message = panelMessage
        panel.prompt = "Grant Access"

        NSApp.activate()
        let response = withExtendedLifetime(filter) { panel.runModal() }
        guard response == .OK, let url = panel.url, Grant.samePath(url, target) else { return false }

        _ = url.startAccessingSecurityScopedResource()
        Grant.active[self] = url
        save(url)
        return probe()
    }

    private func save(_ url: URL) {
        do {
            let data = try url.bookmarkData(options: .withSecurityScope,
                                            includingResourceValuesForKeys: nil,
                                            relativeTo: nil)
            UserDefaults.standard.set(data, forKey: defaultsKey)
        } catch {
            Log.write("could not save grant for \(rawValue): \(error.localizedDescription)")
        }
    }

    static func samePath(_ a: URL, _ b: URL) -> Bool {
        a.resolvingSymlinksInPath().standardizedFileURL.path
            == b.resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: First-run flow

    /// Explains what's needed, then asks for each missing grant in turn.
    /// Returns the grants that are still missing afterwards.
    static func askForMissing(_ missing: [Grant]) -> [Grant] {
        guard !missing.isEmpty else { return [] }
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate()

        let intro = NSAlert()
        intro.messageText = "applewtf needs access to \(missing.count == 1 ? "one settings file" : "two settings files")"
        intro.informativeText = missing.map { "• \($0.summary)" }.joined(separator: "\n")
            + "\n\nA file picker will open for each one. Select the highlighted item and click Grant Access. "
            + "This doesn't need Full Disk Access, and you only need to do it once."
        intro.addButton(withTitle: "Continue")
        intro.addButton(withTitle: "Not Now")
        guard intro.runModal() == .alertFirstButtonReturn else { return missing }

        let stillMissing = missing.filter { !$0.request() }
        if !stillMissing.isEmpty {
            let done = NSAlert()
            done.messageText = "Some access wasn't granted"
            done.informativeText = stillMissing.map { "• \($0.summary)" }.joined(separator: "\n")
                + "\n\napplewtf will keep doing what it can. Run `applewtf install` again to retry."
            done.runModal()
        }
        return stillMissing
    }
}

/// Greys out everything in the panel except the target and the folders leading to it.
private final class OnlyTarget: NSObject, NSOpenSavePanelDelegate {
    let targetPath: String
    init(target: URL) { targetPath = target.resolvingSymlinksInPath().standardizedFileURL.path }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return path == targetPath || targetPath.hasPrefix(path + "/")
    }
}
