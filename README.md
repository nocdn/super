# Super Apps

Three native macOS menu bar apps.

## Download Super and Snap

Get the latest apps from [Releases](https://github.com/nocdn/super/releases/latest).
Download the Super or Snap ZIP, unzip it, and drag the `.app` into **Applications**.
Release downloads are signed and notarized, for **Apple silicon Macs on macOS
26 or later**. Both apps then update themselves (**Check for Updates…** in their
menu, or automatically once a day), each only when that app has changed.

For contributors, [release and signing instructions](Docs/releases.md) explain
automatic versions, required changelog entries, and the one-time Apple setup.

## Snap

- Measure pixels, snap to edges, and pin measurements and guides
- Capture screens, windows, regions, and scrolling webpages; record MP4s and GIFs
- Copy onscreen text, scan QR codes, sum numbers, and pick colors
- Convert media files and HEIC photos from Finder's right-click menu

## Super

- Floating AI Quick Chat with streaming Markdown, attachments, history, and optional web search
- Hold-to-dictate text insertion and a floating mini browser
- Keyboard window positioning, three-finger middle click, and mouse/scrolling improvements
- Trackpad corners: double-tap one to change the volume, lock the Mac, toggle No Sleep, and more
- App Wheel, a radial app switcher opened by a held shortcut or four fingers on the trackpad
- Plain-text paste, automatic clipboard cleanup, and custom JavaScript transformations
- Extra display brightness, lid-close sleep prevention, and maximum fan speed on supported hardware
- Prevent Apple Music from opening unexpectedly from AirPods or media keys (on by default)

## Ecosystem MCP

- Connect MCP-compatible assistants to Apple Calendar and Reminders
- Search, create, update, and reschedule events; create and complete reminders
- Per-service access controls, optional read-only access, and deletion disabled by default
- Authenticated local MCP server with optional remote access

## Quick Start

Requires **macOS 26+** and **Xcode 26+**, not just Command Line Tools. Super also requires **Node.js 22+** to build its bundled React Quick Chat UI (`brew install node`). Node is not needed to run the installed app. Open Xcode once to finish setup and select it under **Xcode > Settings > Locations > Command Line Tools**.

```bash
git clone https://github.com/nocdn/super.git
cd super

# Allow local builds without an Apple signing certificate.
export ALLOW_ADHOC=1
./run.sh both
```

The script stops previous instances, builds, installs to `/Applications`, and launches the selected apps. Open their menu bar icons for settings and shortcuts.

| Command | Apps |
| --- | --- |
| `./run.sh snap` | Snap |
| `./run.sh` | Super |
| `./run.sh ecosystem` | Ecosystem MCP |
| `./run.sh both` | Super and Snap |
| `./run.sh all` | All three |

**Signing:** Ad-hoc builds may need permissions re-granted after rebuilding. For stable signing, install your Apple signing certificate through Xcode and set `export DEVELOPMENT_TEAM=YOUR_TEAM_ID` before running the script. The scripts otherwise default to the maintainer's team.

**Permissions:** Grant the permissions needed by the features you use in System Settings. Enable the Finder extensions under **General > Login Items & Extensions** for right-click actions. Use `--reset` only for broken permission entries or a fresh permission prompt; it clears permissions and, for Super, resets its privileged-helper registration:

```bash
./run.sh both --reset
```

**Setup:** Configure your AI provider and credentials in Super's settings for chat, dictation, and search. Some Snap media conversions require FFmpeg (`brew install ffmpeg`). For Ecosystem MCP, start the server and connect a Streamable HTTP client to `http://127.0.0.1:7357/mcp` by default, using the client token from settings as a bearer token.
