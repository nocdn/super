# Snap

A native macOS menu-bar design utility (PixelSnap-style) for measuring pixels, distances, and UI elements anywhere on screen.

## Features

- **Instant crosshair snapping** — horizontal/vertical guides lock to contrast edges under the cursor
- **Live dimensions** — `Width × Height` in display pixels next to the reticle
- **Smart drag selection** — draw loosely around an element and the box quickly animates inward to its edges
- **Magic guides** — place persistent H/V guides; distances include guide-to-edge measuring
- **Tolerance** — Lenient picks up soft shadows; Strict snaps only to stark edges
- **Hold measurements** — pin distances/boxes on screen while you keep moving
- **Screenshot** — capture clean assets or burn measurements into the image
- **OCR selection** — drag an exact blue region and copy recognized text with configurable line-break and recognition behavior
- **Selection recording** — press `⌘⇧8`, draw an exact purple region, and record it with the configured format, frame rate, scale, audio, and delivery defaults
- **Full screen recording** — press `⌘⇧7` to record the whole screen, or `⌘⇧9` to open the capture toolbar
- **Native settings** — autosaving measuring, recording, and OCR preferences in a standard tabbed macOS window
- **Menu bar only** — no Dock icon; UI appears from the menu bar or while measuring

## Requirements

- macOS 26+ and Xcode 26+
- **Screen Recording** permission (System Settings → Privacy & Security → Screen Recording)

## Build & run

```bash
open snap.xcodeproj
```

Select the **snap** scheme and Run (`⌘R`). Grant Screen Recording when prompted, then launch Snap again if needed.

Or from the CLI:

```bash
xcodebuild -scheme snap -configuration Debug build
```

## Edge-detector regression workflow

The Debug build includes a still-image harness that runs the exact production
`PixelBuffer` and `EdgeDetector` code without showing the live overlay. The
repository includes a clean System Settings title-bar fixture and expected
endpoints for the four rays.

Run the regression test after changing capture or snapping code:

```bash
./Scripts/test-edge-detector.sh
```

It builds Snap, checks the four endpoints, and writes these inspection files to
`/tmp/snap-edge-detector-test/`:

- `annotated.png` — input image with the detected rays drawn in pink
- `normalized.png` — the exact bitmap orientation/color layout analyzed by Snap
- `result.json` — cursor coordinates, endpoints, and measured size

The same command also verifies full-bar shrink wrapping for antialiased text
plus a separate arrow at several starting margins, and for two disconnected
larger controls selected as one group. It also verifies that a uniform empty
selection produces no wrapped bounds.

To try another screenshot and cursor location (image coordinates, origin at the
top-left), pass them as arguments. Custom images render artifacts but skip the
built-in fixture assertions:

```bash
./Scripts/test-edge-detector.sh /path/to/window.png 320 180
```

Run the color-format regression test after changing color conversion code:

```bash
./Scripts/test-sampled-color.sh
```

## Usage

1. Click the **ruler** icon in the menu bar → **Start Measuring**, or press **⌥M**.
2. Move the cursor over any UI — the pink box snaps to nearest edges.
3. **Drag** loosely around an element; the selection animates inward to its detected edges.
4. Click to hold the currently visible ray measurement.
5. **Esc** or **⌥M** to exit.

Open **Settings…** from the menu bar (or press `⌘,`) to customize the three
measurement tolerances, recording FPS and `.mp4`/`.gif` format, OCR mode, and
whether sampled colors copy as HEX, RGB, HSL, or LCH and how long their result
pill remains visible. Snap captures always include the normal pointer; while the
color picker is active, scroll to change its zoom or hold Option for slower,
zoom-scaled loupe movement. Its Color settings control the starting zoom and
whether captures show the loupe.
The OCR line-break checkbox sets the default; holding Option at mouse-up always
temporarily performs the opposite behavior. When “Sum numbers with Control” is
enabled (default), holding Control at mouse-up sums real numbers in the
selection (ignoring version-like multi-dot values such as `1.8.6`) and copies
the total.

### Shortcuts (while measuring)

| Shortcut | Action |
|----------|--------|
| `⌥M` | Toggle measure mode |
| `⌥Z` | Pick an onscreen color → clipboard |
| `Esc` | Exit |
| `⌘⇧4` | Recognize text in an exact blue selection → clipboard |
| `⌘⇧7` | Record the full screen |
| `⌘⇧8` | Draw an exact purple selection → start recording |
| `⌘⇧9` | Open the capture toolbar |
| Click | Hold the visible ray measurement |
| Drag | Smart selection that shrink-wraps to detected edges |
| Hold `X` / `Y` | Show only the horizontal / vertical ray; click to hold it |
| `H` / `V` | Add horizontal / vertical guide |
| Click a held measurement pill | Remove that measurement |
| `⌘Z` / `⌘Y` | Undo / redo measurement and guide changes |
| `⇧H` / `⇧V` | Hold horizontal / vertical distance |
| `B` | Hold current box |
| `⌘S` | Capture clean asset → Desktop + clipboard; while recording, stop and save (plus auto-copy when enabled) |
| `⌘C` | While recording, stop and copy (plus auto-save when enabled) |
| `⌘G` | While recording, stop using the format opposite the configured default |
| `⌘⇧S` | Capture with measurement overlay |
| Scroll or `↑` / `↓` | Tolerance toward lenient / strict |
| `R` | Refresh screen buffer |
| `⇧G` | Clear guides |
| Right-click | Context menu |

## Architecture

```
snap/
  SnapApp.swift              MenuBarExtra + accessory app policy
  Controllers/
    AppState.swift           Shared settings, guides, toast
    MeasurementSession.swift Capture loop, mouse, coordination
  Services/
    ScreenCaptureService.swift   SCScreenshotManager / CGDisplay
    PixelBuffer.swift            Fast BGRA bitmap
    EdgeDetector.swift           1D contrast rays + drag-selection shrink wrap
    HotkeyManager.swift          Global shortcuts
    ScreenshotService.swift      Asset / annotated export
    ClipboardService.swift
  Overlay/
    OverlayWindowController.swift  Per-display borderless windows
    OverlayView.swift              Crosshairs, labels, guides
  MenuBar/
    MenuBarContent.swift
  Models/
    Measurement.swift, Guide.swift, Tolerance.swift
```

### How edge detection works

1. While measuring, the active display is captured (~3×/sec, cached).
2. Every cursor move (~90 Hz), four 1D rays scan left/right/up/down from the cursor.
3. A pixel is an edge when its local RGB contrast exceeds the shared tolerance.
4. User guides are merged if they fall closer than detected edges.
5. Each drag-selection side moves inward as a complete bar and stops when any
   point on that bar reaches an edge; all four results animate together.

This stays fast on 4K/Retina because full-frame work is rare and per-frame work is linear in screen resolution on a single axis only.

## Notes

- Global hotkeys require the app to be running (menu bar icon present).
- Captures are written to `~/Desktop` as `Snap-….png` and also copied to the pasteboard.
- On-device OCR runs PP-OCRv6 on the GPU ([how it works](../Docs/screen-text.md)). Apple's Vision reads the scripts it doesn't know, such as Cyrillic and Korean, and Fast mode. If macOS deleted Vision's compiled model, which happens when the disk runs low, a second, headless copy of Snap (`TextRecognitionHelper`) rebuilds it. That takes about 30 seconds, and the pill says "Preparing OCR model".
- Sandbox is off so ScreenCaptureKit and global event monitors work reliably as a system utility.
