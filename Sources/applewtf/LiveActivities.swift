import Foundation

/// The per-app "hide Live Activity" switch for apps using Protection Override (Accessibility).
///
/// AXVisualSupportAgent lists the apps it's currently showing a pill for in the
/// `DisplayInUseState` blob in com.apple.universalaccess. Hiding goes through libAccessibility's
/// own (private) setter, which updates `APIUsageLiveActivityHiddenClients` in the same domain and
/// notifies the agent. Writing that domain needs the `.universalAccess` grant.
enum LiveActivities {
    private typealias IsHidden = @convention(c) (CFString) -> Bool
    private typealias SetHidden = @convention(c) (CFString, Bool) -> Void

    private static let api: (isHidden: IsHidden, setHidden: SetHidden)? = {
        guard let lib = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY),
              let get = dlsym(lib, "_AXAPIUsageLiveActivityHiddenForClient"),
              let set = dlsym(lib, "_AXAPIUsageSetLiveActivityHiddenForClient")
        else { return nil }
        return (unsafeBitCast(get, to: IsHidden.self), unsafeBitCast(set, to: SetHidden.self))
    }()

    static var available: Bool { api != nil }

    struct Client {
        let id: String
        let name: String
    }

    private static var domain: CFString { Paths.universalAccessDomain as CFString }

    /// Apps AXVisualSupportAgent currently tracks. Reading this domain needs no grant.
    static func currentClients() -> [Client] {
        CFPreferencesAppSynchronize(domain)
        guard let blob = CFPreferencesCopyAppValue("DisplayInUseState" as CFString, domain) as? Data,
              let state = try? PropertyListSerialization.propertyList(from: blob, format: nil) as? [String: Any],
              let entries = state["clients"] as? [[String: Any]]
        else { return [] }

        return entries.compactMap { entry in
            guard let client = entry["client"] as? [String: Any],
                  let key = client["identityKey"] as? String
            else { return nil }
            // identityKey looks like "bundle:com.example.App" (or "path:/usr/local/bin/tool").
            let id = key.split(separator: ":", maxSplits: 1).last.map(String.init) ?? key
            guard !id.isEmpty else { return nil }
            return Client(id: id, name: client["displayName"] as? String ?? id)
        }
    }

    /// Everything currently on the opt-out list, whoever put it there.
    static func hiddenIDs() -> [String] {
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue("APIUsageLiveActivityHiddenClients" as CFString, domain) as? [String] ?? []
    }

    static func isHidden(_ id: String) -> Bool {
        api?.isHidden(id as CFString) ?? false
    }

    static func setHidden(_ id: String, _ hidden: Bool) {
        api?.setHidden(id as CFString, hidden)
    }
}
