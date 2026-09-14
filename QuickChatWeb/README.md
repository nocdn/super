# Quick Chat UI

The complete floating chat interface is React: transcript, composer, attachments,
history, model controls, activity timers and message actions. The macOS panel,
global shortcuts, file/pasteboard operations, credentials, provider clients and
conversation persistence stay in Swift.

## Build

Node.js 22+ is required to build, not to run Super. `./run.sh` and Xcode's **Bundle
Quick Chat React UI** phase install locked dependencies when necessary and bundle
the UI into `Super.app/Contents/Resources/QuickChatWeb`. All scripts, styles,
highlighter grammars and math fonts are local; there is no runtime web server/CDN.

From this directory:

```sh
npm ci
npm run check
npm test
npm run build
```

## Native integration

- `QuickChatWebController` retains one `WKWebView` across panel/history opens and
  restores native state if WebKit restarts
- `QuickChatWebModel` implements native capabilities using the existing
  `ChatSession`, preferences, attachment conversion and history store
- Explicit presentation DTOs exclude credentials, configuration and file paths
- The bridge accepts a fixed set of actions from the main `super-chat://app`
  frame, validates conversation IDs and uses structured JavaScript arguments
- Only changed messages cross the bridge; text appends include their base length
  and sequence, with a full-state recovery path for mismatches
- Message-level subscriptions preserve unchanged DOM/Markdown during streaming
- Streamdown parses saved replies as static Markdown and live replies in blocks
- One prewarmed Shiki/Oniguruma engine handles code, with bounded full-source
  caching and stale-result guards. Code panels use real layout, not estimated
  offscreen heights
- A restricted scheme handler serves bundled assets, existing SF Symbols and
  native-generated thumbnails of current attachments. CSP blocks network,
  frames, forms and scripts in generated Markdown
- CSS defaults to 720×480 with a simple bordered composer, subtle shadow,
  custom SVG spinners and thin inset scrollbars. Lisse smooths code-panel corners
  and draws their borders; Scritto animates activity labels and elapsed counters
- A Radix-based adaptation of Vercel AI Elements' Chain of Thought component
  provides accessible measured-height collapse and animated activity-step entrances
- Width and height can independently use Small, Medium or Large settings; Small width
  retains the original 600px size. Progressive
  scroll-position masks preserve the scrollbar and use a JavaScript fallback
- Optional native `get_date_time` tooling is controlled from Quick Chat settings,
  independently of web search. Debug settings keep focus loss from closing the panel;
  focused Escape and Cmd+Cmd still close it

The legacy SwiftUI renderer remains available to the isolated benchmark as a
reference. The production panel uses React.

## Isolated UI checks

After building Super, run from the repository root:

```sh
./Scripts/test-quick-chat-transcript-loading.sh --web
./Scripts/test-quick-chat-transcript-loading.sh --rendering
./Scripts/test-quick-chat-transcript-loading.sh --debug-settings
```

The runner blocks Keychain reads/writes and provider network requests, uses a
temporary app/preferences/history domain, and cleans up on failure. WebKit's CSP
separately blocks web-process network requests. Tests exercise the actual native
bridge and rendered DOM, including mocked SSE, editing, queueing and scrolling.

For a selected saved record, supply `--history-file <path> --conversation-id <id>`.
It is read-only; original attachment payloads are omitted in memory. Timings
include native history selection, bridge delivery and DOM layout, but not
on-screen compositor presentation or original-image decoding. Settled timings
include five quiet samples. Omit `--web` to run the native reference suite.
