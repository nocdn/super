import CoreGraphics
import Foundation

/// What double-tapping a trackpad corner can do. The raw values are stored.
nonisolated enum TrackpadCornerAction: String, CaseIterable, Sendable {
    case disabled

    case volumeUp
    case volumeDown
    case volumeHalf
    case silenceVolume
    case toggleMute
    case toggleMicrophoneMute

    case playPause
    case nextTrack
    case previousTrack

    case toggleExtraBrightness
    case brightnessUp
    case brightnessDown
    case toggleDarkMode

    case lockScreen
    case turnDisplayOff
    case startScreenSaver
    case sleepMac
    case toggleNoSleep
    case timedNoSleep

    case missionControl
    case appWindows
    case showDesktop
    case screenshotTools

    case quickChat
    case miniBrowser
    case toggleMaxFanSpeed
    case toggleLowerFanSpeed
    case agentQuotaUsage

    var title: String {
        switch self {
        case .disabled: return "Disabled"
        case .volumeUp: return "Volume up 10%"
        case .volumeDown: return "Volume down 10%"
        case .volumeHalf: return "Volume to 50%"
        case .silenceVolume: return "Volume all the way down"
        case .toggleMute: return "Mute or unmute"
        case .toggleMicrophoneMute: return "Mute or unmute microphone"
        case .playPause: return "Play or pause"
        case .nextTrack: return "Next track"
        case .previousTrack: return "Previous track"
        case .toggleExtraBrightness: return "Extra brightness on or off"
        case .brightnessUp: return "Brightness up 10%"
        case .brightnessDown: return "Brightness down 10%"
        case .toggleDarkMode: return "Light or dark mode"
        case .lockScreen: return "Lock the Mac"
        case .turnDisplayOff: return "Turn the display off"
        case .startScreenSaver: return "Start the screen saver"
        case .sleepMac: return "Put the Mac to sleep"
        case .toggleNoSleep: return "No Sleep on or off"
        case .timedNoSleep: return "No Sleep for a set time…"
        case .missionControl: return "Mission Control"
        case .appWindows: return "App windows"
        case .showDesktop: return "Show the desktop"
        case .screenshotTools: return "Screenshot tools"
        case .quickChat: return "Quick Chat"
        case .miniBrowser: return "Mini Browser"
        case .toggleMaxFanSpeed: return "Max fan speed on or off"
        case .toggleLowerFanSpeed: return "Lower fan speed on or off"
        case .agentQuotaUsage: return "Agent quota usage"
        }
    }

    var iconName: String {
        switch self {
        case .disabled: return "circle.slash"
        case .volumeUp: return "speaker.plus.fill"
        case .volumeDown: return "speaker.minus.fill"
        case .volumeHalf: return "speaker.wave.1.fill"
        case .silenceVolume: return "speaker.fill"
        case .toggleMute: return "speaker.slash.fill"
        case .toggleMicrophoneMute: return "mic.slash.fill"
        case .playPause: return "playpause.fill"
        case .nextTrack: return "forward.end.fill"
        case .previousTrack: return "backward.end.fill"
        case .toggleExtraBrightness, .brightnessUp: return "sun.max.fill"
        case .brightnessDown: return "sun.min.fill"
        case .toggleDarkMode: return "circle.lefthalf.filled"
        case .lockScreen: return "lock.fill"
        case .turnDisplayOff: return "display"
        case .startScreenSaver: return "sparkles.tv"
        case .sleepMac: return "moon.fill"
        case .toggleNoSleep: return "cup.and.saucer.fill"
        case .timedNoSleep: return "timer"
        case .missionControl: return "rectangle.3.group.fill"
        case .appWindows: return "macwindow.on.rectangle"
        case .showDesktop: return "menubar.dock.rectangle"
        case .screenshotTools: return "camera.viewfinder"
        case .quickChat: return "bubble.left.fill"
        case .miniBrowser: return "globe"
        case .toggleMaxFanSpeed, .toggleLowerFanSpeed: return "fan.fill"
        case .agentQuotaUsage: return "chart.bar.fill"
        }
    }

    /// The menu's sections, after "Disabled".
    static let sections: [(title: String, actions: [TrackpadCornerAction])] = [
        ("Volume", [.volumeUp, .volumeDown, .volumeHalf, .silenceVolume, .toggleMute, .toggleMicrophoneMute]),
        ("Media", [.playPause, .nextTrack, .previousTrack]),
        ("Display", [.toggleExtraBrightness, .brightnessUp, .brightnessDown, .toggleDarkMode]),
        ("Lock and Sleep", [
            .lockScreen, .turnDisplayOff, .startScreenSaver, .sleepMac, .toggleNoSleep, .timedNoSleep,
        ]),
        ("Windows", [.missionControl, .appWindows, .showDesktop, .screenshotTools]),
        ("Super", [.quickChat, .miniBrowser, .toggleMaxFanSpeed, .toggleLowerFanSpeed, .agentQuotaUsage]),
    ]
}

nonisolated extension TrackpadCorner {
    var defaultAction: TrackpadCornerAction {
        switch self {
        case .topLeft: return .toggleExtraBrightness
        case .topRight: return .toggleNoSleep
        case .bottomLeft: return .lockScreen
        case .bottomRight: return .silenceVolume
        }
    }

    var title: String {
        switch self {
        case .topLeft: return "Top left"
        case .topRight: return "Top right"
        case .bottomLeft: return "Bottom left"
        case .bottomRight: return "Bottom right"
        }
    }

    var symbolName: String {
        switch self {
        case .topLeft: return "arrow.up.left"
        case .topRight: return "arrow.up.right"
        case .bottomLeft: return "arrow.down.left"
        case .bottomRight: return "arrow.down.right"
        }
    }
}

/// Where the corners are and which of them do something.
nonisolated struct TrackpadCornerLayout: Equatable, Sendable {
    /// Millimetres. The upper end keeps the corners of the smallest built-in
    /// trackpads from meeting.
    static let sizeRange = 5...35
    static let defaultSize = 8

    /// Side of each corner's square, in millimetres.
    var size = CGFloat(defaultSize)
    var activeCorners = Set(TrackpadCorner.allCases)

    /// In millimetres from the bottom left of the trackpad.
    func area(of corner: TrackpadCorner, on surface: CGSize) -> CGRect {
        CGRect(
            x: corner == .topLeft || corner == .bottomLeft ? 0 : surface.width - size,
            y: corner == .bottomLeft || corner == .bottomRight ? 0 : surface.height - size,
            width: size,
            height: size
        )
    }

    func activeCorner(at position: CGPoint, on surface: CGSize) -> TrackpadCorner? {
        activeCorners.first { corner in
            // The edges count, and so does the odd reading just past them.
            let area = area(of: corner, on: surface)
            let isInColumn = area.minX == 0 ? position.x <= area.maxX : position.x >= area.minX
            let isInRow = area.minY == 0 ? position.y <= area.maxY : position.y >= area.minY
            return isInColumn && isInRow
        }
    }
}
