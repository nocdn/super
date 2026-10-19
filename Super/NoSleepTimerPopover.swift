import AppKit
import Combine
import SwiftUI

/// Native popover under Super's menu-bar icon for starting a timed No Sleep
/// session. The duration is typed ("2h 40m", "1.5 hours", "until 5pm") or
/// picked from a row of common ones; quiet rounded tiles tint for the
/// current choice, in the style of Snap's tool popovers.
@MainActor
final class NoSleepTimerPopover: NSObject, NSPopoverDelegate {
    static let shared = NoSleepTimerPopover()

    private var popover: NSPopover?
    private var previousApplication: NSRunningApplication?
    private var outsideClickMonitor: Any?
    private let defaults = UserDefaults.standard

    private override init() {
        super.init()
    }

    func toggle() {
        if let popover {
            popover.performClose(nil)
        } else {
            show()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        guard popover === notification.object as? NSPopover else { return }
        popover = nil
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        // Hand focus back to whatever the user was in, unless they already
        // clicked into another app to dismiss the popover.
        if NSWorkspace.shared.frontmostApplication == NSRunningApplication.current,
           let previousApplication, !previousApplication.isTerminated {
            NSApp.yieldActivation(to: previousApplication)
            previousApplication.activate()
        }
        previousApplication = nil
    }

    private func show() {
        guard let button = MenuBarConfirmationPopover.menuBarButton() else {
            SuperLog.warning("no sleep timer popover skipped; status item button not found")
            return
        }
        MenuBarConfirmationPopover.shared.dismiss()

        let model = NoSleepTimerPickerModel(text: lastDuration().fieldText)
        let content = NoSleepTimerPickerView(
            model: model,
            noSleepEnabled: SuperAppState.shared.noSleepLidCloseEnabled,
            onCancel: { [weak self] in
                self?.popover?.performClose(nil)
            },
            onConfirm: { [weak self] duration in
                self?.confirm(duration)
            }
        )
        let host = NSHostingController(rootView: content)
        host.sizingOptions = .preferredContentSize

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = host
        self.popover = popover

        let frontmost = NSWorkspace.shared.frontmostApplication
        previousApplication = frontmost == NSRunningApplication.current ? nil : frontmost
        if button.isHighlighted {
            // The menu extra is open; click it closed so the popover is visible.
            button.performClick(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self, weak button, weak popover] in
                guard let self, let button, let popover else { return }
                self.present(popover, from: button)
            }
        } else {
            present(popover, from: button)
        }
    }

    private func present(_ popover: NSPopover, from button: NSStatusBarButton) {
        guard self.popover === popover else { return }
        MenuBarPopoverPresenter.show(popover, from: button)
        // While Super stays inactive, clicks in other apps need an explicit
        // monitor to dismiss the picker.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.popover?.performClose(nil) }
        }
        SuperLog.info("no sleep timer popover shown")
    }

    private func confirm(_ duration: NoSleepTimerDuration) {
        let appState = SuperAppState.shared
        if duration == .minutes(0) {
            popover?.performClose(nil)
            if appState.noSleepLidCloseEnabled {
                appState.setNoSleepLidCloseEnabled(false)
            }
            return
        }
        defaults.set(duration.storedValue, forKey: SuperPreferenceKey.noSleepTimerLastDuration)
        popover?.performClose(nil)
        appState.startNoSleepLidCloseTimer(duration)
    }

    private func lastDuration() -> NoSleepTimerDuration {
        (defaults.object(forKey: SuperPreferenceKey.noSleepTimerLastDuration) as? Int)
            .map(NoSleepTimerDuration.init(storedValue:))
            ?? NoSleepTimerDuration.defaultDuration
    }
}

private extension NoSleepTimerDuration {
    /// How a duration reads in the field: "2h 40m", or "forever".
    var fieldText: String {
        self == .indefinite ? "forever" : shortLabel
    }
}

@MainActor
private final class NoSleepTimerPickerModel: ObservableObject {
    @Published var text: String
    /// Bumped to put the caret back in the field, with its text selected.
    @Published var focusRequest = 0

    init(text: String) {
        self.text = text
    }

    var duration: NoSleepTimerDuration? {
        NoSleepTimerDurationParser.parse(text)
    }
}

// MARK: - Tile style

/// The fills behind Snap's option tiles: a faint neutral at rest, a light
/// tint for the current choice (or a coloured action), a touch deeper on
/// hover and while held.
private struct NoSleepTilePalette {
    let isDark: Bool

    var restAlpha: Double { isDark ? 0.07 : 0.045 }
    var tintAlpha: Double { isDark ? 0.28 : 0.15 }
    var neutral: Color { isDark ? .white : .black }
    var glyph: Color {
        isDark ? Color.white.opacity(0.75) : Color(.sRGB, red: 0.24, green: 0.24, blue: 0.26, opacity: 0.82)
    }

    func lift(hovered: Bool, held: Bool) -> Double {
        held ? 0.07 : (hovered ? 0.035 : 0)
    }
}

/// A rounded tile that presses in a little while held. `tint` colours it
/// (the accent for the chosen option, red for Cancel); `nil` is neutral.
private struct NoSleepTileButtonStyle: ButtonStyle {
    let tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        NoSleepTile(configuration: configuration, tint: tint)
    }
}

private struct NoSleepTile: View {
    let configuration: ButtonStyle.Configuration
    let tint: Color?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        let palette = NoSleepTilePalette(isDark: colorScheme == .dark)
        let held = configuration.isPressed && isEnabled
        let lift = palette.lift(hovered: isHovered && isEnabled, held: held)
        let fill = tint.map { $0.opacity(palette.tintAlpha + lift) } ?? palette.neutral.opacity(palette.restAlpha + lift)
        configuration.label
            .font(.system(size: NSFont.systemFontSize))
            .monospacedDigit()
            .foregroundStyle(tint ?? palette.glyph)
            .frame(maxWidth: .infinity, minHeight: NoSleepTimerPickerView.tileHeight)
            .background(fill, in: RoundedRectangle(cornerRadius: NoSleepTimerPickerView.tileRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: NoSleepTimerPickerView.tileRadius, style: .continuous))
            .scaleEffect(held && !reduceMotion ? 0.94 : 1)
            .opacity(isEnabled ? 1 : 0.3)
            .animation(.easeOut(duration: held ? 0.06 : 0.18), value: held)
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .animation(.easeOut(duration: 0.2), value: isEnabled)
            .onHover { isHovered = $0 }
    }
}

// MARK: - Content

private struct NoSleepTimerPickerView: View {
    static let padding: CGFloat = 12
    static let rowGap: CGFloat = 10
    static let tileGap: CGFloat = 6
    static let tileHeight: CGFloat = 32
    static let tileRadius: CGFloat = 8
    static let width: CGFloat = 248

    private static let presets: [NoSleepTimerDuration] = [.minutes(30), .minutes(60), .minutes(120), .minutes(240), .indefinite]

    @ObservedObject var model: NoSleepTimerPickerModel
    let noSleepEnabled: Bool
    let onCancel: () -> Void
    let onConfirm: (NoSleepTimerDuration) -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var duration: NoSleepTimerDuration? { model.duration }
    private var turnsOff: Bool { duration == .minutes(0) }
    private var canConfirm: Bool { duration != nil && (!turnsOff || noSleepEnabled) }

    /// What the typing was understood as, or how to type it.
    private var understanding: (text: String, isProblem: Bool) {
        let typed = model.text.trimmingCharacters(in: .whitespaces)
        guard let duration else {
            return typed.isEmpty
                ? ("Try “2h 40m”, “30 mins” or “until 5pm”", false)
                : ("Didn’t catch that. Try “1.5 hours”", true)
        }
        switch duration {
        case .indefinite:
            return ("Until you turn it off", false)
        case .minutes(0):
            return noSleepEnabled ? ("Turns No Sleep off now", false) : ("No Sleep is already off", true)
        case .minutes(let minutes):
            let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
            let time = Calendar.current.isDateInToday(end)
                ? end.formatted(date: .omitted, time: .shortened)
                : end.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            return ("\(duration.spokenLabel), until \(time)", false)
        }
    }

    var body: some View {
        let palette = NoSleepTilePalette(isDark: colorScheme == .dark)
        VStack(alignment: .leading, spacing: Self.rowGap) {
            Text("Keep awake with the lid closed for")
                .font(.system(size: NSFont.smallSystemFontSize))
                .foregroundStyle(.secondary)
                .padding(.leading, 2)

            NoSleepDurationField(model: model, onSubmit: confirm, onCancel: onCancel)
                .padding(.horizontal, 10)
                .frame(height: Self.tileHeight)
                .background(
                    palette.neutral.opacity(palette.restAlpha),
                    in: RoundedRectangle(cornerRadius: Self.tileRadius, style: .continuous)
                )

            HStack(spacing: Self.tileGap) {
                ForEach(Self.presets, id: \.storedValue) { preset in
                    Button(preset.shortLabel) {
                        model.text = preset.fieldText
                        model.focusRequest += 1
                    }
                    .buttonStyle(NoSleepTileButtonStyle(tint: duration == preset ? .accentColor : nil))
                    .help(preset == .indefinite ? "Until turned off" : preset.spokenLabel)
                }
            }

            Text(understanding.text)
                .font(.system(size: NSFont.smallSystemFontSize))
                .foregroundStyle(understanding.isProblem ? Color(nsColor: .systemRed) : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 2)
                .contentTransition(.numericText())
                .animation(.snappy(duration: 0.15), value: understanding.text)

            HStack(spacing: Self.tileGap) {
                Button("Cancel", action: onCancel)
                    .buttonStyle(NoSleepTileButtonStyle(tint: Color(nsColor: .systemRed)))
                    .keyboardShortcut(.cancelAction)
                Button(action: confirm) {
                    Text(turnsOff ? "Turn Off" : "Start")
                }
                .buttonStyle(NoSleepTileButtonStyle(tint: turnsOff ? Color(nsColor: .systemRed) : .accentColor))
                .disabled(!canConfirm)
            }
        }
        .padding(Self.padding)
        .frame(width: Self.width)
    }

    private func confirm() {
        guard canConfirm, let duration else {
            NSSound.beep()
            return
        }
        onConfirm(duration)
    }
}

/// A borderless field in the tile's own look, focused on opening with its
/// text selected, so typing replaces the last duration.
private struct NoSleepDurationField: NSViewRepresentable {
    @ObservedObject var model: NoSleepTimerPickerModel
    let onSubmit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: model.text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.placeholderString = "2h 40m"
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        context.coordinator.focus(field)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != model.text {
            field.stringValue = model.text
        }
        if context.coordinator.focusRequest != model.focusRequest {
            context.coordinator.focusRequest = model.focusRequest
            context.coordinator.focus(field)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NoSleepDurationField
        var focusRequest: Int

        init(_ parent: NoSleepDurationField) {
            self.parent = parent
            focusRequest = parent.model.focusRequest
        }

        /// Once the popover's window exists, the field takes the keyboard
        /// with everything selected.
        func focus(_ field: NSTextField) {
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                window.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.model.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}
