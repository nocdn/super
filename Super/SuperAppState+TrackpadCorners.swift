import Foundation

extension SuperAppState {
    /// Performs a trackpad corner's action, with a confirmation where the
    /// effect can't be seen.
    func perform(_ action: TrackpadCornerAction) {
        switch action {
        case .disabled:
            break

        case .volumeUp:
            changeVolume(by: 0.1)
        case .volumeDown:
            changeVolume(by: -0.1)
        case .volumeHalf:
            setVolume(0.5, isIncrease: (SoundControl.volume ?? 0) <= 0.5)
        case .silenceVolume:
            if SoundControl.setVolume(0) || SoundControl.setMuted(true, .output) {
                confirm("Volume", isOn: false, .colored("off"))
            } else {
                confirmUnavailable("Volume")
            }
        case .toggleMute:
            toggleMute(.output, name: "Sound")
        case .toggleMicrophoneMute:
            toggleMute(.input, name: "Microphone")

        case .playPause:
            MediaKey.playPause.press()
        case .nextTrack:
            MediaKey.next.press()
        case .previousTrack:
            MediaKey.previous.press()

        case .toggleExtraBrightness:
            setBrightScreenEnabled(!brightScreenEnabled)
        case .brightnessUp:
            changeBrightness(by: 0.1)
        case .brightnessDown:
            changeBrightness(by: -0.1)
        case .toggleDarkMode:
            if !SystemAppearance.toggleDarkMode() {
                confirmUnavailable("Appearance")
            }

        case .lockScreen:
            ScreenLock.lock()
        case .turnDisplayOff:
            PowerControl.turnDisplayOff()
        case .startScreenSaver:
            SystemApp.screenSaver.open()
        case .sleepMac:
            if !PowerControl.sleepMac() {
                SuperLog.warning("macOS refused to sleep; noSleepLidCloseEnabled=\(noSleepLidCloseEnabled)")
                confirm(
                    "Sleep",
                    isOn: false,
                    .colored(noSleepLidCloseEnabled ? "blocked by No Sleep" : "unavailable")
                )
            }
        case .toggleNoSleep:
            setNoSleepLidCloseEnabled(!noSleepLidCloseEnabled)
        case .timedNoSleep:
            NoSleepTimerPopover.shared.toggle()

        case .missionControl:
            SystemApp.missionControl.open()
        case .showDesktop:
            SystemApp.missionControl.open(arguments: ["1"])
        case .appWindows:
            SystemApp.missionControl.open(arguments: ["2"])
        case .screenshotTools:
            SystemApp.screenshot.open()

        case .quickChat:
            if quickChatEnabled {
                openQuickChat()
            } else {
                confirm("Quick Chat", isOn: false)
            }
        case .miniBrowser:
            setMiniBrowserEnabled(!miniBrowserEnabled)
        case .toggleMaxFanSpeed:
            setMaxFanSpeedEnabled(!maxFanSpeedEnabled)
        case .toggleLowerFanSpeed:
            setLowerFanSpeedEnabled(!lowerFanSpeedEnabled)
        case .agentQuotaUsage:
            if agentQuotaUsageEnabled {
                AgentQuotaUsageController.shared.togglePopover()
            } else {
                confirm("Agent quota usage", isOn: false)
            }
        }
    }

    private func changeVolume(by step: Float) {
        guard let volume = SoundControl.volume else {
            confirmUnavailable("Volume")
            return
        }
        setVolume(volume + step, isIncrease: step > 0)
    }

    private func setVolume(_ volume: Float, isIncrease: Bool) {
        let volume = min(max(volume, 0), 1)
        guard SoundControl.setVolume(volume) else {
            confirmUnavailable("Volume")
            return
        }
        // Like the volume keys, turning a muted Mac up unmutes it.
        if isIncrease, SoundControl.isMuted(.output) == true {
            _ = SoundControl.setMuted(false, .output)
        }
        confirm("Volume", isOn: isIncrease, .plain(volume.formatted(.percent.precision(.fractionLength(0)))))
    }

    private func toggleMute(_ direction: SoundControl.Direction, name: String) {
        guard let isMuted = SoundControl.isMuted(direction),
              SoundControl.setMuted(!isMuted, direction) else {
            confirmUnavailable(name)
            return
        }
        confirm(name, isOn: isMuted, .colored(isMuted ? "unmuted" : "muted"))
    }

    private func changeBrightness(by step: Float) {
        guard let level = DisplayBrightness.change(by: step) else {
            confirmUnavailable("Brightness")
            return
        }
        confirm("Brightness", isOn: step > 0, .plain(level.formatted(.percent.precision(.fractionLength(0)))))
    }

    private func confirmUnavailable(_ feature: String) {
        SuperLog.warning("trackpad corner action is unavailable; feature=\(feature)")
        confirm(feature, isOn: false, .colored("can’t be changed here"))
    }

    private func confirm(_ feature: String, isOn: Bool, _ status: MenuBarConfirmationText.Status? = nil) {
        MenuBarConfirmationPopover.shared.show(feature: feature, isEnabled: isOn, status: status)
    }
}
