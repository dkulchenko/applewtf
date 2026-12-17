import Foundation

/// Control Center's "Allow in the menu bar" list.
///
/// It's stored as `trackedApplications` in Control Center's group-container preferences: a
/// binary plist holding a Swift `Dictionary<Location, Entry>` encoded by `PropertyListEncoder`.
/// Dictionaries with non-string keys encode as a flat `[key, value, key, value, ...]` array,
/// with each key shaped like `{"bundle": {"_0": "<bundle id>"}}` and each value like
/// `{"isAllowed": Bool, "location": <key>, "menuItemLocations": [<key>]}`.
///
/// AXVisualSupportAgent's fallback icon can't be switched off in System Settings, but
/// MenuBarAgent still honours an `isAllowed: false` entry for it.
enum MenuBarAllowlist {
    private static let key = "trackedApplications" as CFString
    private static var domain: CFString { Paths.controlCenterDomain as CFString }

    private static func location(_ bundleID: String) -> [String: Any] {
        ["bundle": ["_0": bundleID]]
    }

    private static func bundleID(ofLocation value: Any) -> String? {
        ((value as? [String: Any])?["bundle"] as? [String: Any])?["_0"] as? String
    }

    private static func load() -> [Any]? {
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard let data = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Data
        else { return [] } // No list yet: treat as empty.
        guard let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any],
              list.count % 2 == 0
        else { return nil } // Unrecognised format: refuse to touch it.
        return list
    }

    /// `true`/`false` if there's an entry for the app, `nil` if there's none (allowed by default).
    static func isAllowed(_ bundleID: String) -> Bool? {
        guard let list = load() else { return nil }
        for i in stride(from: 0, to: list.count, by: 2) where Self.bundleID(ofLocation: list[i]) == bundleID {
            return (list[i + 1] as? [String: Any])?["isAllowed"] as? Bool
        }
        return nil
    }

    /// Sets the app's entry, preserving every other entry and any extra fields on this one.
    /// Returns false if the list couldn't be parsed or the write wasn't accepted.
    @discardableResult
    static func setAllowed(_ allowed: Bool, for bundleID: String) -> Bool {
        guard var list = load() else { return false }

        if let i = stride(from: 0, to: list.count, by: 2).first(where: { Self.bundleID(ofLocation: list[$0]) == bundleID }) {
            var entry = list[i + 1] as? [String: Any] ?? [:]
            entry["isAllowed"] = allowed
            if entry["location"] == nil { entry["location"] = location(bundleID) }
            if entry["menuItemLocations"] == nil { entry["menuItemLocations"] = [location(bundleID)] }
            list[i + 1] = entry
        } else {
            list.append(location(bundleID))
            list.append([
                "isAllowed": allowed,
                "location": location(bundleID),
                "menuItemLocations": [location(bundleID)],
            ] as [String: Any])
        }

        guard let data = try? PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0)
        else { return false }
        CFPreferencesSetValue(key, data as CFData, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    /// AppKit's own saved visibility for an app's first status item (stored in that app's
    /// per-host preferences). Setting it to false for AXVisualSupportAgent keeps its icon hidden
    /// when the agent re-creates it; `nil` removes the override.
    static func setStatusItemVisible(_ visible: Bool?, for bundleID: String) {
        let pref = "NSStatusItem VisibleCC Item-0" as CFString
        let value: CFPropertyList? = visible.map { $0 ? kCFBooleanTrue : kCFBooleanFalse }
        CFPreferencesSetValue(pref, value, bundleID as CFString, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        CFPreferencesSynchronize(bundleID as CFString, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    }
}
