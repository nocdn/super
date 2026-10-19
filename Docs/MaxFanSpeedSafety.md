**Max fan speed safety review — 15 September 2026**

Scope: the 16-inch MacBook Pro with M2 Pro and 14-inch MacBook Pro with M5 Pro. Reviewed the SMC wire format, hardware writes and readback, privileged XPC service, heartbeat recovery, sleep/wake handling, app termination, and toggle state.

Normal switching between the firmware-reported maximum RPM and automatic cooling is a reasonable use of these fans. It increases cooling while enabled, and handing control back lets macOS choose the speed appropriate to the current temperatures. This is an engineering assessment, not an Apple certification: Apple does not publish a supported API or a hardware-safety guarantee for these private SMC writes. The original implementation had gaps that needed fixing before treating its “safe maximum” claim as verified.

| Hardware | Evidence | Fan limits and interface |
| --- | --- | --- |
| M2 Pro, 16-inch, Mac14,10 | Read directly on the connected Mac, macOS 26.5.2 | Two fans: 1,350–5,349 and 1,458–5,777 RPM; `flt ` RPM values; `ui8 ` uppercase `F0Md`/`F1Md`; `Ftst` absent |
| M5 Pro, 14-inch, Mac17,9 | Independent compatibility report and attached raw SMC dump, macOS 26.5.2 | Two fans: 2,317–7,826 RPM each; `flt ` RPM values; `ui8 ` lowercase `F0md`/`F1md`; `Ftst` absent; maximum and automatic operation reported working |

The M5 values are evidence for the interface, not constants embedded in Super. Super reads the actual limits on every activation. The user's M5 has not been available for a local hardware test.

The main findings and fixes were:

1. **100% duty cycle was not a verified RPM limit.** The old code wrote `F{n}Dc=1.0` alongside the RPM target and accepted duty ≥98% as success even if the RPM target was wrong. On the connected M2, maximum RPM was observed at roughly 59% and 68% duty. That does not prove the old duty write caused overspeed, but it does disprove treating 100% duty as equivalent to the reported maximum RPM. The duty write and success shortcut were removed
2. **SMC reads could report false success.** Metadata/read operations checked the IOKit result without consistently checking the separate firmware result. Types were not validated, oversized/truncated payloads were not rejected, and non-finite floats could reach integer logging conversions. The decoder now validates both result layers, the 80-byte response, exact payload sizes, key names, expected types, and finite numeric values. Failed key probes are distinguished from confirmed missing keys
3. **Fan validation happened after entering manual mode.** A bad second fan could be discovered after the first fan had already changed. Both fans are now validated before any activation write. Each target uses its own captured, validated maximum. The target is written immediately after that fan enters manual mode
4. **The diagnostic override affected more than fan speed.** The old code enabled `Ftst` whenever present. Independent macOS research associates this flag with suppression of thermal-controller target/reclaim behavior. Super now requires direct manual-mode support and never enables `Ftst`. Hardware that needs that diagnostic unlock is refused. Recovery can still clear a flag left by an older version
5. **Returning to automatic could be falsely confirmed.** Fan modes 0/3 were accepted even if clearing `Ftst` failed. Recovery now requires acknowledged automatic-mode commands, stable automatic readback, and a cleared or confirmed-absent diagnostic flag. It retries failed writes, attempts every discoverable fan even if `FNum` is temporarily unreadable, and does not depend on successful RPM telemetry. It does not write a zero RPM target
6. **A different feature could keep an abandoned fan override alive.** Heartbeats previously renewed a single shared timestamp. If a fan off request failed while No Sleep remained active, its heartbeat could keep renewing the fan hold. Each feature now has a separate lease and the heartbeat carries both requested states. A heartbeat cannot create a released hold, and successful activation is published on the client queue before its next heartbeat
7. **Sleep recovery had two competing owners.** The app's sleep observer removed its fan hold, then its wake observer could try to reapply while the daemon still considered the Mac asleep. The daemon now owns the transition: restore before acknowledging sleep, preserve a live requested hold, and reapply only after wake and a client heartbeat. Failed restoration retains a recovery request. Delayed wake callbacks are ignored if another sleep has intervened
8. **A requested target was not proof of physical rotation.** Activation now waits up to 15 seconds for both tachometers to reach within 5% of their maxima. The tolerance accommodates measured speed variation; it does not allow commanding RPM above the reported limit. Ignored targets, stalled fans, failed reads, and failed heartbeat reapplication trigger automatic restoration. A failed rollback is surfaced instead of silently discarded

The daemon uses monotonic uptime for its 15-second leases, checks them every five seconds, handles termination signals, and is restarted by launchd through `KeepAlive`. It checks unconfirmed hardware state at startup and retries pending recovery. Normal loss of client heartbeats should initiate recovery within approximately 15–20 seconds, with extra time possible for a current hardware operation or recovery retry. These are software safeguards; they cannot guarantee recovery from an unresponsive SMC, a disabled helper, or a failed operating system.

The first hardware run also exposed asynchronous SMC readback: successful write acknowledgements briefly preceded visible mode/target changes. An initial revision rejected the old readings too soon and could mistake cached automatic state for completed rollback. This was fixed before delivery. Activation allows up to two seconds for mode/target propagation; recovery always submits an explicit automatic-mode command for every fan, then requires automatic readings to remain stable for at least half a second. The regression tests now model delayed commands and verify that pending manual writes cannot strand a fan after rollback.

Maximum fan speed does not guarantee a cool-running processor under every workload. Apple manages performance and temperature separately. The practical costs are noise, fan power consumption, and ordinary mechanical wear; no quantified fan-life or safe-toggle-count claim is made. There is no need for Super to force the fans to stop when the toggle is turned off. Automatic control may keep them spinning quickly while the Mac is hot, and can stop them when cooling is no longer needed.

Verification uses `./Scripts/test-max-fan-speed.sh`: 12 focused tests with injected SMC responses and time, compiled in Swift 6 mode with warnings treated as errors. They cover both observed mode-key formats and fan limits, failed firmware reads/writes, invalid preflight data, partial activation rollback, stuck diagnostic flags, telemetry/discovery failure, measured spin-up, privilege enforcement, and independent lease expiry. They do not open real SMC connections, access Keychain, initialize app preferences, use the network, or request authorization.

The installed signed app also provides explicit diagnostic commands, handled before normal app state initializes:

```sh
# Read-only; can be used while Super is running
/Applications/Super.app/Contents/MacOS/Super --fan-status

# Explicit recovery through the installed helper, including an orphaned manual state
/Applications/Super.app/Contents/MacOS/Super --fan-auto

# Quit Super first. Uses an already-installed matching helper; no installation prompt.
# Exercises maximum, both profile switches, automatic restore, and heartbeat loss.
# Lower-speed switching requires nominal thermal state and fresh safe automatic demand.
/Applications/Super.app/Contents/MacOS/Super --fan-safety-check
```

The hardware check requires an initial automatic state, verifies actual RPM, and attempts automatic restoration on failure. Its heartbeat-loss phase stops the diagnostic client's timer without sending an off request. This verifies the running daemon's watchdog without intentionally crashing a user app. Quit Super and other fan controllers before running either command that changes fan state. Reopen Super after the command finishes.

Lower mode sets each fan to the greater of its 40%-of-range floor and the existing cooling target. Higher automatic demand is retained instead of rejected, and transient actual RPM while a fan coasts down is not mistaken for a new cooling request. Switching from maximum first restores automatic control and gives unchanged maximum targets up to two seconds to update before sampling demand. A genuine maximum cooling request is retained rather than triggering a timeout. Firmware limits, measured target verification, thermal-pressure recovery, and sleep cancellation remain enforced. The app immediately displays the newly selected mode throughout this background handoff; additional shortcuts replace the pending selection without overlapping hardware operations.

Live results on the connected M2 Pro, using the installed signed app and matching root helper:

| Check | Observed result |
| --- | --- |
| Baseline | Both fans in system mode 3, target/actual 0 RPM |
| Maximum activation | Both targets matched their unchanged firmware limits: 5,349 and 5,777 RPM; both mode 1 |
| Rotation after the verified ramp and a further two seconds | 5,329 and 5,696 RPM, within 1.5% of their targets |
| Explicit off | Both fan modes returned to 0; successful stable readback |
| Second activation, followed by stopped client heartbeats | The daemon restored automatic control after **15.7 seconds**, without an off request |
| Continued independent observation | Both fans later reached system mode 3, with target and actual RPM back at 0 |
| Helper replacement with an orphaned manual state | The replacement helper adopted the existing manual fans and restored automatic control; both subsequently reached mode 3 and 0 RPM |
| Isolated regression tests | All 12 pass, including delayed acknowledgements |
| Build/install | `./run.sh` succeeded with the stable signing identity and preserved existing TCC permissions |

The live diagnostic ended with `PASS: measured maximum, explicit off, and lost-heartbeat recovery`. Observations of fan spin-down continued after the diagnostic completed, to check that automatic mode stayed restored after pending commands settled.

Limits of verification: the menu-bar-only UI was unavailable to the native automation tool, so the live check exercised the same installed privileged helper through Super's diagnostic entry point rather than clicking the SwiftUI toggle. A physical sleep/wake cycle was not forced during the review; its control flow was inspected and its lease transitions are covered by tests. The M5 was not available for this September review; its later on-device check is recorded below.

On 19 October 2026, the installed signed app and helper passed the expanded diagnostic on the M5 Pro (`Mac17,9`). Both maximum targets were 7,826 RPM. Switching to lower mode reached the 4,520 RPM targets, with actual readings of 4,430 and 4,529 RPM; switching back confirmed measured maximum speed again. Explicit off succeeded and stopped heartbeats restored automatic control after 15.1 seconds. A subsequent read confirmed both fans remained automatic. All 17 fake-hardware tests also passed, including both switch directions, cooling-demand timeout, and cancellation during the handoff. Native automation did not trigger the global shortcuts, so the physical check used the diagnostic path; immediate icon and popover behavior still needs an interactive shortcut check.

Sources, checked 15 September 2026:

- [Apple: fans and fan noise](https://support.apple.com/en-us/101576) explains temperature-driven cooling and normal higher fan speeds; its Apple Silicon recovery advice is closing/opening the lid or restarting
- [Apple: Power Modes](https://support.apple.com/en-bn/101613) explicitly supports higher fan speeds in High Power Mode on the 14-inch M5 Pro; this documents Apple's own mode, not an endorsement of third-party SMC writes
- [M5 Pro 14-inch compatibility report](https://github.com/ProducerGuy/ThermalForge/issues/26) and [raw SMC dump](https://github.com/user-attachments/files/29857957/discover.txt) provide model-specific key types, casing, limits, and reported maximum/automatic behavior
- [Macs Fan Control release notes](https://crystalidea.com/macs-fan-control/release-notes) record M5 Pro/Max support in 1.5.21. Its public GitHub repository is an issue tracker, so it was not treated as proof of proprietary helper implementation details
- [macos-smc-fan research](https://github.com/agoodkind/macos-smc-fan/blob/31a1feae0c4999ebd8cdddfbd90d2c98182091b8/docs/research.md) describes direct mode, key casing, firmware result codes and `Ftst`, while explicitly distinguishing tested behavior from inferences
- [Stats fan control](https://github.com/exelban/stats/blob/8a404560331b59c012b0ce022e3da95d5049751f/SMC/smc.swift) and [ThermalForge fan control](https://github.com/ProducerGuy/ThermalForge/blob/3fbaa527aee05a5a0ed2606f00b50254df9d614f/Sources/ThermalForgeCore/FanControl.swift) provide independent RPM-target implementations. Their existence alone is not a safety guarantee; their diagnostic unlocks and unrelated custom-curve behavior were not copied
- [Asahi Linux SMC driver](https://github.com/AsahiLinux/linux/blob/77cb8f24c2381a8abb7272d7bbdec548d6426a8a/drivers/hwmon/macsmc-hwmon.c) explicitly validates requests against per-fan limits rather than relying on SMC bounds checks. Its [documentation](https://github.com/AsahiLinux/linux/blob/77cb8f24c2381a8abb7272d7bbdec548d6426a8a/Documentation/hwmon/macsmc-hwmon.rst) says fail-safe overheating recovery from arbitrary manual control cannot be proven. This is Linux evidence, not a claim that its entire control path matches macOS
