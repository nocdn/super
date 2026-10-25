# Prevent Apple Music

Enabled by default. The Super menu and **Settings → Prevent Apple Music** toggle
the same persisted preference. While enabled, Super closes Music whenever it
opens, including manual launches, and closes an existing Music instance when the
feature starts. Turn it off to use Apple Music. It requires no extra permissions.

## Implementation choices

- [noTunes](https://github.com/tombonez/noTunes/blob/master/noTunes/AppDelegate.swift)
  uses `NSWorkspace.willLaunchApplicationNotification` and
  `NSRunningApplication.forceTerminate()`. Super uses that public API approach,
  plus launch-completion and activation fallbacks, scans on enable/wake/session
  activation, and a short bounded retry sequence for early termination failures.
- [Music Decoy](https://github.com/FuzzyIdeas/MusicDecoy) runs a helper with Music's
  bundle identifier. Its documentation describes ScriptingBridge compatibility
  issues. Super keeps its own identity and does not install a decoy helper.
- [Mac Media Key Forwarder](https://github.com/quentinlesceller/macmediakeyforwarder)
  captures keyboard media events and sends player commands. Super leaves media
  events, player selection, and `rcd` alone, so native play/pause routing remains
  available to other apps, including Bluetooth controls that bypass keyboard taps.

This closes Music as its launch is announced; it is not a system-level launch
denial. A brief Dock/window flash is possible. It does not choose a replacement
player or promise to resume a player that macOS no longer considers active.
It does no periodic polling while idle and makes no persistent system changes.

## Verification

Run `Scripts/test-music-launch-blocker.sh` for isolated controller tests. They use
fake applications and a private notification center; no real app is closed and
no production preferences, Keychain entries, logs, or network services are used.

On a Mac with AirPods, check an idle stem press, play/pause in your usual player,
repeated idle presses, and another press after sleep/wake. Music should close if
it attempts to open. Disable the feature and confirm Music can open, then enable
it again. The macOS launch notifications are documented in
[Apple's NSWorkspace reference](https://developer.apple.com/documentation/appkit/nsworkspace/willlaunchapplicationnotification).
