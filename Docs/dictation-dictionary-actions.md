# Add selected text to the Dictation Dictionary

Select a word or short phrase in another app, then choose **Add to Dictation
Dictionary** from its right-click menu. macOS or the host app may place the
action inside **Services**. It is also available from the app's Services menu.
Apps must support macOS text Services for this entry to appear.

The default global shortcut is **Control–Option–Command–D**. Change or clear it
in **Super Settings → Dictate → Add to Dictation Dictionary**. The shortcut
uses Super's existing Accessibility permission to read the selected text.
If an app does not expose its selection through Accessibility, use the
Services action instead. Super does not simulate Copy or change the clipboard.
The default is left unassigned if it conflicts with an existing Super shortcut.

Both actions save to the same Dictionary field used by Dictate. Case and
Unicode-equivalent duplicates are ignored. A selection becomes one entry:
empty text, commas, internal line breaks or control characters, entries over
255 characters, and additions beyond 500 entries are rejected with feedback.
An unfinished invalid edit in Settings is preserved instead of overwritten.
The selected text stays in place, and the dictionary's enabled setting stays
unchanged. Granite picks up additions on the next recording, within its
existing keyword budget; saving an entry does not run the speech model.

The native action uses Apple's [Services architecture](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/introduction.html),
with [service properties](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/properties.html)
and an [AppKit provider](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/SysServices/Articles/providing.html).
It advertises text input and no output, so the host does not replace the selection.

Run `Scripts/test-dictate-networking.sh` for isolated persistence, validation,
duplicate, dictionary-capacity, and Services-pasteboard checks. These use an
isolated preferences suite and a private pasteboard rather than the user's
dictionary or clipboard.
