# applewtf

Hides two macOS 27.3 indicators that appear for apps using **System & App Protection
Override** (formerly Accessibility):

1. the **Live Activity pill** each such app gets in the menu bar, and
2. the **fallback menu bar icon** AXVisualSupportAgent leaves behind once the pills are hidden.
   System Settings won't let you switch that icon off.

It runs as a small per-user background agent. It doesn't need root, Full Disk Access or
Accessibility, and nothing goes in `/Applications`.

## Build and install

You only need the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/dkulchenko/applewtf.git
cd applewtf
make install
```

This builds a release binary, ad-hoc signs it, copies it to
`~/Library/Application Support/applewtf/`, and starts it with a LaunchAgent. On first start it
asks for two permissions, one file picker each:

| Permission | What you pick | Why |
|---|---|---|
| Universal Access | `~/Library/Preferences/com.apple.universalaccess.plist` | Write access to the Live Activity opt-out list |
| Control Center | `~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences` | Write access to the menu bar allowlist |

Each picker greys out everything except the one item you need. The grants are saved as
security-scoped bookmarks in applewtf's own preferences (`local.applewtf`).

`make install` waits until you've answered the prompts, then reports whether both
permissions were granted. To retry a missing permission, run `make install` again.

```sh
make status       # permissions, agent state, what's hidden
make uninstall    # undo applewtf's changes and remove it
```

You can run the binary directly too: `applewtf install | status | uninstall [--keep-changes]`.
`uninstall` only reverts what applewtf itself changed. It leaves alone pills you hid some
other way.

## How it works

**Live Activity pills.** AXVisualSupportAgent records the apps it's currently showing a pill
for in `DisplayInUseState` (`com.apple.universalaccess`). applewtf hides each new one through
libAccessibility's private `_AXAPIUsageSetLiveActivityHiddenForClient`. That function updates
`APIUsageLiveActivityHiddenClients` and notifies the agent.

**Fallback icon.** MenuBarAgent reads `trackedApplications` from Control Center's
group-container preferences. That's a `PropertyListEncoder`-encoded Swift dictionary, stored
as a flat `[key, value, ...]` array. applewtf sets the entry for
`com.apple.accessibility.AXVisualSupportAgent` to `isAllowed: false` and preserves every other
entry. MenuBarAgent creates the icon as allowed no matter what the list says, and removes it
only when the entry *changes* to false. So while the icon can't exist (screen locked, or one of
the two agents restarting), applewtf leaves the entry at true. When the icon could come back
(unlock, wake, a new Live Activity, an agent relaunch), applewtf watches MenuBarAgent's count
of visible menu bar items (`MenuBarAnalytics.lastReportedTrailingItemCount`) for a second or
two. As soon as the count goes up, it writes false once, and the icon disappears ~25–35 ms
after it was drawn. If the icon might already be on screen (at startup, for example), it
pulses the entry true → false over 60 ms.

**Energy use.** The agent is event-driven and spends almost all its time asleep. App Nap stays
on, except during the short watches above: for 1.5–5 seconds after an unlock, wake or new
Live Activity, it reads the item count every 10 ms. Otherwise it doesn't poll and doesn't watch
any files. The preference files involved are rewritten every few seconds, so watching them
would wake the agent constantly. It wakes for:

- screen lock and unlock, wake, and returning from fast user switching,
- app launches, `com.apple.coregraphics.eventTapAdded` and
  `com.apple.TCC.kTCCServiceAccessibility.authorization.changed`. These are the same signals
  AXVisualSupportAgent uses to notice new Protection Override apps,
- AXVisualSupportAgent or MenuBarAgent exiting. This is a kernel process-exit event, not
  polling,
- a 15-minute safety check with 5 minutes of timer tolerance.

## Files

| Path | What |
|---|---|
| `~/Library/Application Support/applewtf/applewtf` | The installed binary |
| `~/Library/LaunchAgents/local.applewtf.plist` | Starts the agent at login |
| `~/Library/Logs/applewtf.log` | Agent log, one line per action |
| `~/Library/Preferences/local.applewtf.plist` | Saved grants and a record of what it changed |

## Caveats

- This relies on private, undocumented macOS internals, so a macOS update can break it.
- Grants survived both rebuilds and agent restarts in testing. If one ever stops working
  (`make status` shows it missing), run `make install` again to re-grant it.
- Without Accessibility permission applewtf can't see *which* menu bar icons are showing, only
  MenuBarAgent's count of them. So it only watches at the moments the icon tends to come back,
  and a brief flash is still possible at unlock.
