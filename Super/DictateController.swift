import Accelerate
import AppKit
@preconcurrency import AVFoundation
import Carbon.HIToolbox
import QuartzCore
import SharedUI

@MainActor
final class DictateController {
    var onMicrophoneAuthorizationChanged: ((String) -> Void)?

    private let holdMonitor = RightOptionHoldMonitor()
    private let audioCapture = TemporaryMicrophoneCaptureController()
    private let indicatorPresenter = DictateIndicatorPresenter()
    private let textInserter: DictateTextInserter
    private var isEnabled = false
    private var isShortcutRecording = false
    private var activeHoldID: UUID?
    private var capturingHoldID: UUID?
    private var startTask: Task<Void, Never>?
    private var transcriptionTask: Task<Void, Never>?
    private var transcriptionID: UUID?
    private var connectionWarmupTask: Task<Void, Never>?
    private var lastConnectionWarmup: (provider: DictateProvider, startedAt: CFTimeInterval)?
    private var accessibilityWarmupTask: Task<Void, Never>?
    private var clipboardPreparationTask: Task<Void, Never>?
    private var clipboardPreparationID: UUID?
    private var assemblyAILiveUpload: DictateAssemblyAILiveUpload?
    /// Cartesia, Microsoft MAI, Mistral or Fish Audio realtime socket for the current hold.
    private var realtimeStream: DictateRealtimeStream?
    private var appleSpeechStream: DictateAppleSpeechStream?
    private var localChunks: (any DictateLocalAudioSession)?
    private var cohereWarmupTask: Task<Void, Never>?
    private var releaseSpeculation: DictateReleaseSpeculation?
    /// When the trigger was physically released. The hold itself ends after
    /// the toggle grace, but latency is measured from the release.
    private var releaseGraceStartedAt: CFTimeInterval?
    /// Offline mode's model, held resident for the current hold.
    private var localRecording: (id: UUID, modelID: String)?
    /// The offline fallback's model, held while the current dictation looks
    /// like it may need it.
    private var offlineFallbackWarmup: (id: UUID, modelID: String)?
    /// Warms the offline fallback if no transcript arrives soon after release.
    private var offlineFallbackTimer: Task<Void, Never>?
    /// OCR of the screen, started at key-down for the cleanup.
    private var screenContextTask: Task<DictateScreenContext.Snapshot?, Never>?
    /// The current dictation's app, window title, field text and recent
    /// dictations, for Super Cleanup and the saved training example.
    private var dictationContext: DictateDictationContext?
    /// The app being dictated into, read at key-down for the cleanup prompt.
    private var targetAppName: String?
    /// Last dictation activity phase written to `active-dictation.json` so
    /// `./run.sh` can hold restarts until an in-progress dictation finishes.
    private var activeActivityPhase: String?

    init() {
        textInserter = DictateTextInserter(pasteTargetChecker: DictateAccessibilityPasteTargetChecker(
            log: { SuperLog.info($0) }
        ), restorationFailureHandler: { error in
            let failure = DictateOperationFailure(error)
            DictatePreferences.shared.setRuntimeError(failure)
            SuperLog.error(
                "Dictate clipboard restoration failed; error=\(failure.message)"
            )
            NSSound.beep()
        }, log: { SuperLog.info($0) })
        let savedRecordings = DictateSavedRecordings.shared
        savedRecordings.transcriber = { audio in
            try await DictateController.transcribeSavedRecording(audio)
        }
        savedRecordings.isTransient = { DictateController.isTransientTranscriptionFailure($0) }
        // Background retries wait while a dictation is recording or
        // processing, so they never compete with it for the cleanup model.
        savedRecordings.canRetryNow = { [weak self] in
            guard let self else { return true }
            return activeHoldID == nil && !isProcessingTranscription
        }
        savedRecordings.start()
        textInserter.onRestorationFinished = { [weak self] in
            guard let self, activeHoldID != nil || capturingHoldID != nil else { return }
            startClipboardPreparation()
        }
        textInserter.onRestorationTaskSettled = { [weak self] in
            self?.syncActivityFile()
        }
        Self.clearStaleActivityFileIfNeeded()
        holdMonitor.onHoldBegan = { [weak self] triggerTimestamp in
            self?.beginHold(triggerTimestamp: triggerTimestamp)
        }
        holdMonitor.onHoldLatched = { [weak self] in
            self?.indicatorPresenter.latchRecording()
        }
        indicatorPresenter.onCancel = { [weak self] in
            SuperLog.info("Dictate discarded; reason=pill cancel button")
            self?.holdMonitor.cancelUntilRelease()
        }
        indicatorPresenter.onConfirm = { [weak self] in
            self?.holdMonitor.finishLatchedHold()
        }
        // The Modal cleanup is ready: the release will go to the GPU.
        NotificationCenter.default.addObserver(
            forName: DictateModalGemmaSession.primedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.indicatorPresenter.bump() }
        }
        // The cloud cleanup's prompt is cached: a longer dictation's
        // release gets the fast cleanup.
        NotificationCenter.default.addObserver(
            forName: Self.cleanupPrimedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.indicatorPresenter.bump() }
        }
        holdMonitor.onHoldEnded = { [weak self] reason in
            self?.endHold(reason: reason)
        }
        holdMonitor.onReleaseGraceBegan = { [weak self] in
            self?.releaseGraceStartedAt = CACurrentMediaTime()
            self?.realtimeStream?.beginReleaseGrace()
            self?.stopCohereWarmup()
            self?.startReleaseSpeculation()
        }
        holdMonitor.onReleaseGraceCancelled = { [weak self] in
            self?.releaseGraceStartedAt = nil
            self?.realtimeStream?.cancelReleaseGrace()
            if let self, let id = self.capturingHoldID { self.startCohereWarmup(holdID: id) }
            self?.cancelReleaseSpeculation(reason: "pressed again or cancelled")
        }
        holdMonitor.onCancellationRequested = { [weak self] in
            self?.cancelCurrentHold(immediate: true)
        }
        audioCapture.onCaptureInvalidated = { [weak self] in
            // The input changed under the recording. Keep what was said so
            // far instead of discarding it: finish and transcribe it.
            SuperLog.warning("Dictate microphone capture was invalidated; finishing and transcribing captured audio")
            self?.holdMonitor.finishEarly()
        }
        audioCapture.onCaptureTerminated = { [weak self] error in
            guard let self else { return }
            switch error {
            case .durationLimitReached:
                SuperLog.info("Dictate recording limit reached; finishing and transcribing captured audio")
                holdMonitor.finishEarly()
            default:
                reportCaptureFailure(error)
                holdMonitor.cancelUntilRelease()
            }
        }
    }

    var microphoneAuthorizationStatusText: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return "Allowed"
        case .notDetermined:
            return "Not requested"
        case .denied:
            return "Denied"
        case .restricted:
            return "Restricted"
        @unknown default:
            return "Unknown"
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else {
            refreshMonitor()
            return
        }
        isEnabled = enabled
        if enabled {
            let preferences = DictatePreferences.shared
            if preferences.provider == .localParakeet,
               preferences.parakeetModelID == DictateProviderCatalog.graniteLocal.id,
               DictateGraniteFiles.isInstalled {
                Task { try? await DictateGranite.shared.ensureReady() }
            }
            if preferences.provider == .localParakeet,
               let model = DictateCohereModel(rawValue: preferences.parakeetModelID) {
                Task { await DictateCohere.backend(model).prepareIfInstalled() }
            }
            // Loads the screen text recognizer at launch, not mid-dictation.
            if DictatePreferences.shared.shouldCaptureScreenContext {
                DictateScreenContext.warmUpRecognition()
            }
        } else {
            connectionWarmupTask?.cancel()
            connectionWarmupTask = nil
            lastConnectionWarmup = nil
            cancelCurrentHold(immediate: true)
        }
        refreshMonitor()
    }

    func setShortcut(_ shortcut: DictateShortcut) {
        holdMonitor.setShortcut(shortcut)
    }

    func setHandsFreeShortcut(_ shortcut: DictateShortcut) {
        holdMonitor.setHandsFreeShortcut(shortcut)
    }

    func setShortcutRecordingActive(_ active: Bool) {
        guard isShortcutRecording != active else { return }
        isShortcutRecording = active
        if active {
            cancelCurrentHold(immediate: true)
        }
        refreshMonitor()
    }

    func requestMicrophoneAccess() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await ensureMicrophoneAccess()
        }
    }

    func microphoneAuthorizationDidChange() {
        onMicrophoneAuthorizationChanged?(microphoneAuthorizationStatusText)
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            holdMonitor.cancelUntilRelease()
        }
    }

    func beginPreparingForTermination() {
        isEnabled = false
        connectionWarmupTask?.cancel()
        connectionWarmupTask = nil
        holdMonitor.stop()
        cancelCurrentHold(immediate: true)
        clearActivityFile()
        DictateS1MiniServer.shared.stop()
        DictateParakeetServer.shared.stop()
        DictateGranite.shared.stop()
    }

    func prepareForTermination() async -> Bool {
        beginPreparingForTermination()
        await DictateCohere.stop()
        return await textInserter.prepareForTermination()
    }

    private func refreshMonitor() {
        holdMonitor.setEnabled(
            DictateHoldAdmissionPolicy.isAvailable(
                isEnabled: isEnabled,
                isShortcutRecording: isShortcutRecording,
                isProcessing: isProcessingTranscription
            )
        )
        setProcessingEscapeMonitored(isProcessingTranscription)
    }

    /// The shortcut monitor (and its Escape) is off while a transcription
    /// processes, so Escape is listened for on its own then: it discards
    /// the dictation however long the work is taking (a model still
    /// loading, say). A late result is ignored, as for any discarded one.
    private var processingEscapeMonitors: [Any] = []

    private func setProcessingEscapeMonitored(_ monitored: Bool) {
        guard monitored != !processingEscapeMonitors.isEmpty else { return }
        guard monitored else {
            processingEscapeMonitors.forEach(NSEvent.removeMonitor)
            processingEscapeMonitors = []
            return
        }
        let handle: (NSEvent) -> Void = { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape), !event.isARepeat else { return }
            // After the event, so the monitor isn't removed from inside its own handler.
            Task { @MainActor in
                guard let self, self.isProcessingTranscription else { return }
                SuperLog.info("Dictate discarded; reason=escape while processing")
                self.cancelCurrentHold(immediate: true)
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handle) {
            processingEscapeMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            handle(event)
            return event
        }) {
            processingEscapeMonitors.append(local)
        }
    }

    private func beginHold(triggerTimestamp: CFTimeInterval) {
        guard DictateHoldAdmissionPolicy.isAvailable(
            isEnabled: isEnabled,
            isShortcutRecording: isShortcutRecording,
            isProcessing: isProcessingTranscription
        ) else {
            if isProcessingTranscription {
                SuperLog.info(
                    "Dictate shortcut ignored while transcription is processing"
                )
            }
            return
        }
        let holdID = UUID()
        activeHoldID = holdID
        capturingHoldID = nil
        releaseGraceStartedAt = nil
        syncActivityFile()
        guard indicatorPresenter.showWaiting(triggerTimestamp: triggerTimestamp) else {
            activeHoldID = nil
            syncActivityFile()
            holdMonitor.cancelUntilRelease()
            return
        }
        warmTranscriptionConnection()
        if !DictateSavedRecordings.shared.isOnline {
            warmOfflineFallback(reason: "no network at key-down")
        }
        warmPasteTargetAccessibility()
        prepareClipboardForRecording(holdID: holdID)
        startScreenContextCaptureIfNeeded()
        targetAppName = NSWorkspace.shared.frontmostApplication?.localizedName
        startDictationContext()
        Self.ensureS1MiniIfNeeded()
        Self.prefillSuperCleanupIfNeeded(screenContext: screenContextTask, dictation: dictationContext)
        Self.startModalGemmaIfNeeded(screenContext: screenContextTask, dictation: dictationContext)
        Self.warmCloudCleanupPromptIfNeeded(
            screenContext: screenContextTask,
            dictation: dictationContext,
            app: targetAppName,
            stillRecording: { [weak self] in self?.activeHoldID == holdID }
        )
        ensureLocalTranscriptionIfNeeded(holdID: holdID)
        startTask?.cancel()
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(16))
            } catch {
                return
            }
            guard activeHoldID == holdID,
                  holdMonitor.isRecordingSessionActive else { return }
            let permissionPromptWasRequired = AVCaptureDevice.authorizationStatus(for: .audio)
                == .notDetermined
            let granted = await ensureMicrophoneAccess()
            let mayStartCapture = DictateStartPolicy.shouldStartCapture(
                microphoneAccessGranted: granted,
                permissionPromptWasRequired: permissionPromptWasRequired,
                recordingSessionIsActive: holdMonitor.isRecordingSessionActive
            )
            guard activeHoldID == holdID else { return }
            if permissionPromptWasRequired {
                holdMonitor.cancelUntilRelease()
                if activeHoldID == holdID {
                    cancelCurrentHold()
                }
                return
            }
            guard !Task.isCancelled,
                  activeHoldID == holdID,
                  isEnabled,
                  !isShortcutRecording,
                  mayStartCapture else {
                if activeHoldID == holdID {
                    holdMonitor.cancelUntilRelease()
                    cancelCurrentHold()
                }
                return
            }
            var liveUpload: DictateAssemblyAILiveUpload?
            var realtime: DictateRealtimeStream?
            var appleSpeech: DictateAppleSpeechStream?
            var localChunks: (any DictateLocalAudioSession)?
            do {
                // Created before capture so the tap hook handed to start()
                // sees every buffer from the first tap.
                liveUpload = Self.makeLiveUploadIfSupported()
                realtime = Self.makeRealtimeStreamIfSupported()
                appleSpeech = Self.makeAppleSpeechStreamIfSupported()
                localChunks = Self.makeLocalChunksIfEnabled(recordingID: dictationContext?.id ?? holdID)
                let tapHook: ((AVAudioPCMBuffer) -> Void)?
                if liveUpload != nil || realtime != nil || appleSpeech != nil {
                    tapHook = { [weak liveUpload, weak realtime, weak appleSpeech] buffer in
                        liveUpload?.appendTapBuffer(buffer)
                        realtime?.appendTapBuffer(buffer)
                        appleSpeech?.appendTapBuffer(buffer)
                    }
                } else {
                    tapHook = nil
                }
                let capture = try await audioCapture.start(
                    tapHook: tapHook,
                    targetSampleSink: localChunks.map { chunks in
                        { @Sendable [weak chunks] samples in chunks?.append(samples) }
                    },
                    preparationChunkDuration: localChunks is DictateGraniteStream ? 0.1 : nil
                )
                guard activeHoldID == holdID else {
                    liveUpload?.cancel()
                    realtime?.cancel()
                    appleSpeech?.cancel()
                    localChunks?.cancel()
                    audioCapture.stopAndDiscard()
                    return
                }
                capturingHoldID = holdID
                indicatorPresenter.connect(levelSource: capture.levelSource)
                DictateRecordingCue.playReady()
                assemblyAILiveUpload = liveUpload
                realtimeStream = realtime
                realtime?.onFailure = { [weak self] _ in
                    Task { @MainActor in self?.warmOfflineFallback(reason: "live stream failed") }
                }
                appleSpeechStream = appleSpeech
                self.localChunks = localChunks
                if localChunks != nil {
                    SuperLog.info("Dictate local block transcription started; audio transcribes on-device while recording")
                }
                if appleSpeech != nil {
                    SuperLog.info("Dictate Apple speech stream started; audio transcribes on-device while recording")
                }
                if let realtime {
                    SuperLog.info(
                        "Dictate realtime stream started; provider=\(realtime.provider.rawValue); audio streams while recording"
                    )
                }
                if liveUpload != nil {
                    SuperLog.info("Dictate live upload started")
                }
                SuperLog.info("Dictate microphone capture started")
                guard holdMonitor.reconcilePhysicalState() else { return }
            } catch is CancellationError {
                liveUpload?.cancel()
                realtime?.cancel()
                appleSpeech?.cancel()
                localChunks?.cancel()
                return
            } catch {
                liveUpload?.cancel()
                realtime?.cancel()
                appleSpeech?.cancel()
                localChunks?.cancel()
                // A superseded startup can finish after the user has already
                // begun another attempt. Its failure must not cancel that one.
                guard !Task.isCancelled, activeHoldID == holdID else { return }
                let failure = DictateOperationFailure(error)
                SuperLog.error(
                    "Dictate microphone capture could not start; error=\(failure.message)"
                )
                DictatePreferences.shared.setRuntimeError(failure)
                NSSound.beep()
                holdMonitor.cancelUntilRelease()
                if activeHoldID == holdID {
                    cancelCurrentHold()
                }
            }
            startTask = nil
        }
    }

    private func endHold(reason: RightOptionHoldState.EndReason) {
        switch reason {
        case .released:
            finishCurrentHold()
        case .cancelled:
            cancelCurrentHold()
        }
    }

    /// Opens the chunked AssemblyAI upload so the server transcribes while
    /// the user speaks. Nil (single POST) unless a streaming AssemblyAI
    /// provider is selected and an API key is stored.
    private static func makeLiveUploadIfSupported() -> DictateAssemblyAILiveUpload? {
        let preferences = DictatePreferences.shared
        let provider = preferences.provider
        let target: DictateLiveUploadTarget
        let rewriteMode: DictateAssemblyAIRewriteMode?
        switch provider {
        case .assemblyAI:
            target = .assemblyAIDictation
            rewriteMode = preferences.assemblyAIRewriteMode
        case .assemblyAISync:
            target = .assemblyAISync
            rewriteMode = nil
        default:
            return nil
        }
        let apiKey = preferences.apiKey(for: provider)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return DictateAssemblyAILiveUpload.start(
            apiKey: apiKey,
            target: target,
            keyterms: preferences.dictionaryTerms(for: provider),
            rewriteMode: rewriteMode
        )
    }

    /// Opens the provider's realtime socket so it transcribes while the
    /// user speaks. Nil (batch fallback) without a usable key or, for
    /// Microsoft MAI, a valid resource and deployment.
    private static func makeRealtimeStreamIfSupported() -> DictateRealtimeStream? {
        let preferences = DictatePreferences.shared
        let apiKey = preferences.apiKey(for: preferences.provider)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch preferences.provider {
        case .cartesia:
            return DictateCartesiaRealtimeAdapter.stream(
                apiKey: apiKey,
                modelID: preferences.modelID(for: .cartesia),
                language: preferences.cartesiaLanguage,
                keyterms: preferences.dictionaryTerms(for: .cartesia)
            )
        case .microsoftMAI:
            guard let target = preferences.microsoftMAITarget else { return nil }
            return DictateMicrosoftMAIRealtimeAdapter.stream(
                apiKey: apiKey, target: target, language: preferences.microsoftMAILanguage
            )
        case .mistral:
            return DictateMistralRealtimeAdapter.stream(
                apiKey: apiKey,
                delay: preferences.mistralDelay,
                language: preferences.mistralLanguage,
                contextBias: preferences.dictionaryTerms(for: .mistral)
            )
        case .fishAudio:
            return DictateFishAudioRealtimeAdapter.stream(
                apiKey: apiKey,
                turnMode: preferences.fishAudioTurnMode,
                terms: preferences.dictionaryTerms(for: .fishAudio)
            )
        case .assemblyAIRealtime:
            return DictateAssemblyAIRealtimeAdapter.stream(
                apiKey: apiKey, dictionary: preferences.dictionaryTerms(for: .assemblyAIRealtime),
                modelID: preferences.modelID(for: .assemblyAIRealtime)
            )
        case .elevenLabs:
            return DictateElevenLabsRealtimeAdapter.stream(apiKey: apiKey)
        case .gemini:
            return DictateGeminiRealtimeAdapter.stream(
                apiKey: apiKey,
                language: preferences.geminiLanguage,
                vocabulary: preferences.dictionaryTerms(for: .gemini)
            )
        default:
            return nil
        }
    }

    /// Starts Apple's on-device analyzer so it transcribes while the user
    /// speaks. Nil unless Apple is the provider.
    /// The trigger was released: transcribe the untranscribed tail and run
    /// the cleanup now, during the toggle grace, instead of after it. Used
    /// at hold end only if nothing was said after the release.
    private func startReleaseSpeculation() {
        cancelReleaseSpeculation(reason: nil)
        guard capturingHoldID != nil,
              let rate = audioCapture.captureSampleRate else { return }
        let configuration = DictatePreferences.shared.configuration()
        guard configuration.provider == .localParakeet else { return }
        if let model = DictateCohereModel(rawValue: configuration.modelID),
           DictateCohereFiles.isInstalled(model) {
            startCohereReleaseSpeculation(
                model: model,
                rate: rate,
                configuration: configuration
            )
            return
        }
        guard let chunks = localChunks as? DictateLocalChunkedTranscription else { return }
        let target = Double(DictateLocalChunkedTranscription.sampleRate)
        let point = chunks.speculationPoint()
        let nativeStart = Int((Double(point.sample) * rate / target).rounded(.down))
        guard let recent = audioCapture.recentSamples(from: nativeStart) else { return }
        let coveredSample = point.sample + Int((Double(recent.samples.count) * target / rate).rounded())
        let screenContext = screenContextTask
        let dictation = dictationContext
        let targetApp = targetAppName
        let samples = recent.samples
        let task = Task.detached(priority: .userInitiated) { () -> String? in
            guard let tail = DictateLocalChunkedTranscription.resample(samples, from: rate) else { return nil }
            do {
                let transcript = try await chunks.speculativeTranscript(at: point, tail: tail)
                try Task.checkCancellation()
                guard !transcript.isEmpty else { return nil }
                let cleaned = await Self.cleanUpIfEnabled(
                    transcript,
                    configuration: configuration,
                    screenContext: screenContext,
                    dictation: dictation,
                    targetApp: targetApp
                )
                try Task.checkCancellation()
                return cleaned
            } catch {
                return nil
            }
        }
        releaseSpeculation = DictateReleaseSpeculation(
            task: task,
            coveredSample: coveredSample,
            startedAt: CACurrentMediaTime(),
            checksPreparedAudio: false
        )
        SuperLog.info(
            "Dictate release speculation started; queuedBlocks=\(point.blocks); tailSeconds=\(String(format: "%.2f", Double(samples.count) / rate))"
        )
    }

    /// Starts Cohere (Nano or 2B) at key release while the short-hold toggle
    /// grace runs. Used at hold end only when no speech arrives after release.
    private func startCohereReleaseSpeculation(
        model: DictateCohereModel,
        rate: Double,
        configuration: DictateProviderConfiguration
    ) {
        guard localChunks?.hasBlocks != true else { return }
        guard let recent = audioCapture.recentSamples(from: 0),
              !recent.samples.isEmpty else { return }
        let target = DictateAudioProcessor.targetSampleRate
        let coveredSample = Int((Double(recent.samples.count) * target / rate).rounded(.down))
        let samples = recent.samples
        let recordingID = dictationContext?.id ?? capturingHoldID
        let screenContext = screenContextTask
        let dictation = dictationContext
        let targetApp = targetAppName
        let task = Task.detached(priority: .userInitiated) { () -> String? in
            do {
                let prepared = try DictateAudioProcessor.prepare(
                    DictateRawAudio(samples: samples, sampleRate: rate)
                )
                try Task.checkCancellation()
                let transcript = try await DictateCohere.backend(model).transcribe(
                    wavData: prepared.data,
                    recordingID: recordingID,
                    phase: "release"
                )
                try Task.checkCancellation()
                guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let cleaned = await Self.cleanUpIfEnabled(
                    transcript,
                    configuration: configuration,
                    screenContext: screenContext,
                    dictation: dictation,
                    targetApp: targetApp
                )
                try Task.checkCancellation()
                return cleaned
            } catch {
                return nil
            }
        }
        releaseSpeculation = DictateReleaseSpeculation(
            task: task,
            coveredSample: coveredSample,
            startedAt: CACurrentMediaTime(),
            checksPreparedAudio: true
        )
        SuperLog.info(
            "Dictate release speculation started; model=\(model.rawValue); audioSeconds=\(String(format: "%.2f", Double(samples.count) / rate))"
        )
    }

    private func cancelReleaseSpeculation(reason: String?) {
        guard let speculation = releaseSpeculation else { return }
        releaseSpeculation = nil
        speculation.cancel()
        if let reason {
            SuperLog.info("Dictate release speculation discarded; reason=\(reason)")
        }
    }

    /// The early result, when nothing was said after the release. Call
    /// after the recording's `prepare()` returned, so both the blocks and
    /// `preparedAudio` hold every sample.
    private static func releaseSpeculationResult(
        _ speculation: DictateReleaseSpeculation?,
        blocks: (any DictateLocalAudioSession)?,
        preparedAudio: DictatePreparedAudio
    ) async -> String? {
        guard let speculation else { return nil }
        let hasTrailingSpeech: Bool
        if let blocks = blocks as? DictateLocalChunkedTranscription {
            hasTrailingSpeech = blocks.hasSpeech(from: speculation.coveredSample)
        } else if speculation.checksPreparedAudio {
            hasTrailingSpeech = preparedAudio.hasSpeech(from: speculation.coveredSample)
        } else {
            speculation.cancel()
            return nil
        }
        guard !hasTrailingSpeech else {
            speculation.cancel()
            SuperLog.info("Dictate release speculation discarded; reason=speech after release")
            return nil
        }
        guard let text = await speculation.task.value else {
            SuperLog.info("Dictate release speculation discarded; reason=early transcription failed")
            return nil
        }
        blocks?.cancel()
        SuperLog.info(
            "Dictate release speculation used; millisecondsSinceRelease=\(Int((CACurrentMediaTime() - speculation.startedAt) * 1000))"
        )
        return text
    }

    /// Transcribes local-model dictations in blocks while recording when
    /// "Transcribe while you speak" is on, through the same local path as a
    /// whole recording.
    private static func makeLocalChunksIfEnabled(recordingID: UUID?) -> (any DictateLocalAudioSession)? {
        let preferences = DictatePreferences.shared
        guard preferences.provider == .localParakeet,
              preferences.localChunkedTranscriptionEnabled else { return nil }
        // Super Cleanup prefills each finished block while the user speaks,
        // so release leaves only the last block's tokens to process.
        var onProgress: DictateLocalChunkedTranscription.ProgressHandler?
        if preferences.cleanupActive,
           preferences.cleanupModel == .superCleanup,
           preferences.isCleanupEnabled(for: .localParakeet) {
            onProgress = { transcript in
                Task { await DictateSuperCleanup.shared.extendPrefill(transcriptSoFar: transcript) }
            }
        } else if preferences.cleanupActive,
                  preferences.cleanupModel == .superCleanupV11,
                  preferences.isCleanupEnabled(for: .localParakeet) {
            onProgress = { transcript in
                Task { await DictateSuperCleanupNanbeige.shared.extendPrefill(transcriptSoFar: transcript) }
            }
        } else if preferences.cleanupActive,
                  preferences.cleanupModel == .modalGemma,
                  preferences.isCleanupEnabled(for: .localParakeet) {
            // The Modal worker prefills each finished block the same way.
            onProgress = { transcript in
                DictateModalGemmaSession.current?.sendPartial(transcript)
            }
        }
        if let cohereModel = DictateCohereModel(rawValue: preferences.parakeetModelID) {
            guard DictateCohereFiles.isInstalled(cohereModel) else { return nil }
            // Keeps full recording context up to 35 s, and past 35 s cuts at
            // Cohere's exact quietest-window boundary in the background so release
            // only transcribes the remaining tail.
            return DictateCohereChunkedSession(
                transcribe: { pcm, phase in
                    try await DictateCohere.backend(cohereModel).transcribe(
                        pcmData: pcm,
                        recordingID: recordingID,
                        phase: phase
                    )
                },
                onProgress: onProgress
            )
        }
        let configuration = DictateProviderConfiguration(
            provider: .localParakeet,
            modelID: preferences.parakeetModelID,
            apiKey: ""
        )
        if configuration.modelID == DictateProviderCatalog.graniteLocal.id {
            return DictateGranite.shared.makeStream(dictionary: preferences.dictionaryTerms(for: .localParakeet))
        }
        return DictateLocalChunkedTranscription(
            blockSizing: configuration.modelID == DictateProviderCatalog.barkProLocal.id ? .bark : .standard,
            transcribe: { wav in
                do {
                    return try await DictateTranscriptionClient.transcribe(
                        audioData: wav,
                        format: "wav",
                        mimeType: "audio/wav",
                        configuration: configuration
                    )
                } catch DictateTranscriptionError.emptyTranscript {
                    // A block of breath or noise; the rest still counts.
                    return ""
                }
            },
            onProgress: onProgress
        )
    }

    private static func makeAppleSpeechStreamIfSupported() -> DictateAppleSpeechStream? {
        let preferences = DictatePreferences.shared
        guard preferences.provider == .apple else { return nil }
        return DictateAppleSpeechStream(settings: preferences.appleSpeechSettings)
    }

    /// Reads the screen at key-down, before the pill or any paste changes
    /// it, so the text is ready by key-up for the cleanup.
    private func startScreenContextCaptureIfNeeded() {
        screenContextTask?.cancel()
        screenContextTask = nil
        guard DictatePreferences.shared.shouldCaptureScreenContext else { return }
        guard DictateScreenContext.hasPermission else {
            SuperLog.warning("Dictate screen context skipped; Screen Recording permission is not granted")
            return
        }
        screenContextTask = Task.detached(priority: .userInitiated) {
            do {
                let snapshot = try await DictateScreenContext.capture()
                DictateLog.info(
                    "Dictate screen context captured; chars=\(snapshot.text.count); lines=\(snapshot.lineCount); truncated=\(snapshot.truncated); captureMilliseconds=\(snapshot.captureMilliseconds); ocrMilliseconds=\(snapshot.ocrMilliseconds); text=\(String(reflecting: snapshot.text))"
                )
                return snapshot
            } catch {
                DictateLog.warning("Dictate screen context failed; error=\(error.localizedDescription)")
                return nil
            }
        }
    }

    /// Starts this dictation's context at key-down: the target app, the
    /// user's recent dictations into it, and the focused window's title and
    /// field text (plus, for training data, its Accessibility text), read off
    /// the main thread. Kept when Super Cleanup will
    /// use it or the dictation is saved for training.
    private func startDictationContext() {
        let preferences = DictatePreferences.shared
        let contextCleanup = preferences.cleanupActive
            && preferences.cleanupModel.usesDictationContext
            && preferences.isCleanupEnabled(for: preferences.provider)
        guard contextCleanup || preferences.saveDictationsForTraining else {
            dictationContext = nil
            return
        }
        let application = NSWorkspace.shared.frontmostApplication
        // Training data only: the window's own text, to compare with OCR.
        let accessibilityText = preferences.saveDictationsForTraining
            ? application.map { application in
                let processID = application.processIdentifier
                return Task.detached(priority: .utility) { () -> DictateAccessibilityText.Snapshot? in
                    let snapshot = DictateAccessibilityText.capture(applicationPID: processID)
                    DictateLog.info(
                        "Dictate accessibility text captured; lines=\(snapshot?.lines.count ?? 0); elements=\(snapshot?.elements ?? 0); truncated=\(snapshot?.truncated ?? false); milliseconds=\(snapshot?.milliseconds ?? 0)"
                    )
                    return snapshot
                }
            }
            : nil
        dictationContext = DictateDictationContext(
            app: application?.localizedName,
            bundleID: application?.bundleIdentifier,
            processID: application?.processIdentifier,
            dictionary: preferences.cleanupDictionaryTerms,
            recent: DictateDictationLog.shared.recent(app: application?.bundleIdentifier ?? application?.localizedName),
            accessibilityText: accessibilityText
        )
    }

    /// Loads S1-mini or opens the Groq connection while the user speaks,
    /// so cleanup at key-up starts on a warm path. Startup never blocks
    /// dictation. The offline fallback's cleanup warms with its model, in
    /// `warmOfflineFallback(reason:)`.
    private static func ensureS1MiniIfNeeded() {
        DictatePreferences.shared.prepareCleanup()
    }

    /// Loads the on-device cleanup an offline-mode dictation with this
    /// configuration would use, if any.
    private static func warmLocalCleanup(for configuration: DictateProviderConfiguration) {
        let preferences = DictatePreferences.shared
        guard preferences.isCleanupEnabled(for: configuration.provider),
              DictateProviderCatalog.cleanup(provider: configuration.provider, modelID: configuration.modelID) == .optional,
              preferences.cleanupModel.service == nil,
              preferences.cleanupModel != .modalGemma else { return }
        Task {
            if preferences.cleanupModel == .superCleanupV11 {
                try? await DictateSuperCleanupNanbeige.shared.ensureReady()
            } else if preferences.cleanupModel == .superCleanup {
                try? await DictateSuperCleanup.shared.ensureReady()
            } else {
                await DictateS1MiniServer.shared.ensureReady()
            }
        }
    }

    /// Runs Super Cleanup's prompt up to the transcript while the user
    /// speaks: the app, window, dictionary, screen, recent and field text are
    /// known within a moment of key-down, so key-up only pays for the transcript. Skipped
    /// unless this dictation may use it, which with a cloud cleanup means a
    /// short transcript.
    private static func prefillSuperCleanupIfNeeded(
        screenContext: Task<DictateScreenContext.Snapshot?, Never>?,
        dictation: DictateDictationContext?
    ) {
        let preferences = DictatePreferences.shared
        let useV11 = preferences.cleanupModel == .superCleanupV11
        guard preferences.cleanupActive,
              useV11 || preferences.cleanupModel == .superCleanup || preferences.routesShortCleanupOnDevice,
              preferences.isCleanupEnabled(for: preferences.provider),
              let dictation else { return }
        Task.detached(priority: .userInitiated) {
            // The OCR takes about half a second, well within most dictations.
            let screen = await screenContext?.value?.text
            let promptContext = await dictation.promptContext(screen: screen)
            if useV11 {
                await DictateSuperCleanupNanbeige.shared.prefill(promptContext)
            } else {
                await DictateSuperCleanup.shared.prefill(promptContext)
            }
        }
    }

    /// Bumps the pill (`cleanupPrimedNotification`) once the cloud cleanup's
    /// prompt warm-up lands. Super Cleanup being ready for a short dictation
    /// doesn't bump: it is ready within half a second of almost every one.
    nonisolated static let cleanupPrimedNotification = Notification.Name("DictateController.cleanupPrimed")

    @MainActor
    private static func postCleanupPrimed() {
        NotificationCenter.default.post(name: cleanupPrimedNotification, object: nil)
    }

    /// Sends Cerebras this dictation's exact system prompt once the screen is
    /// read, so its prompt cache holds it by key-up and the cleanup only
    /// processes the transcript. Uses the same dictionary, prompt, screen and
    /// app the cleanup will send; a mismatch only costs the cache hit.
    ///
    /// The warm-up costs as much as the cleanup itself. When short
    /// dictations go to Super Cleanup on this Mac, it waits until the
    /// recording passes `shortDictationWarmUpDelay`, so most of them never
    /// pay for one. Over 1,052 saved dictations a 6 s wait skipped it for
    /// 334 of 397 up to 100 characters and missed 4 of 655 longer ones
    /// (5 s: 295 skipped, 1 missed; 7 s: 360, 18; 10 s: 387, 67).
    /// The pill bumps once it is cached, while still recording.
    /// Without the warm-up the cleanup still works, slower in the tail:
    /// 2026-11-15, 76 vs 60 requests, median 301 vs 275 ms, p90 701 vs 407 ms.
    private static func warmCloudCleanupPromptIfNeeded(
        screenContext: Task<DictateScreenContext.Snapshot?, Never>?,
        dictation: DictateDictationContext?,
        app: String?,
        stillRecording: @escaping @MainActor @Sendable () -> Bool
    ) {
        let preferences = DictatePreferences.shared
        guard preferences.cleanupActive,
              let service = preferences.cleanupModel.service,
              service.warmsPrompt,
              preferences.isCleanupEnabled(for: preferences.provider) else { return }
        let apiKey = preferences.cleanupAPIKey(for: service).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { return }
        let dictionary = preferences.cleanupDictionaryTerms
        let prompt = preferences.cloudCleanupPrompt
        let warmUpAt = preferences.routesShortCleanupOnDevice
            ? CACurrentMediaTime() + shortDictationWarmUpDelay
            : nil
        Task.detached(priority: .userInitiated) {
            // The OCR takes about half a second, well within most dictations.
            let screen = await screenContext?.value?.text
            if let warmUpAt {
                let wait = warmUpAt - CACurrentMediaTime()
                if wait > 0 {
                    try? await Task.sleep(for: .seconds(wait))
                }
                guard await stillRecording() else {
                    DictateLog.info("Dictate cleanup prompt warmup skipped; service=\(service.id); released within \(Int(shortDictationWarmUpDelay)) s, likely short enough for Super Cleanup")
                    return
                }
            }
            let context = await cloudCleanupContext(dictionary: dictionary, screen: screen, app: app, dictation: dictation)
            let startedAt = CACurrentMediaTime()
            let warmed = await DictateCloudCleanup.warmPrompt(
                service: service,
                prompt: prompt,
                context: context,
                apiKey: apiKey
            )
            let milliseconds = Int((CACurrentMediaTime() - startedAt) * 1_000)
            if warmed != nil, await stillRecording() {
                await postCleanupPrimed()
            }
            DictateLog.info(
                "Dictate cleanup prompt warmup; service=\(service.id); succeeded=\(warmed != nil); milliseconds=\(milliseconds); promptTokens=\(warmed?.promptTokens.map(String.init) ?? "unavailable"); cachedTokens=\(warmed?.cachedTokens.map(String.init) ?? "unavailable"); serverMilliseconds=\(warmed?.serverMilliseconds.map(String.init) ?? "unavailable")"
            )
        }
    }

    /// How long a recording runs before the cloud prompt warm-up goes out,
    /// when short dictations go to Super Cleanup instead.
    nonisolated private static let shortDictationWarmUpDelay: CFTimeInterval = 6

    /// The cloud cleanup's context: everything Super Cleanup sees, trimmed
    /// the same way. The prompt warm-up and the cleanup both build it here so
    /// their system prompts match exactly.
    nonisolated private static func cloudCleanupContext(
        dictionary: [String],
        screen: String?,
        app: String?,
        dictation: DictateDictationContext?
    ) async -> DictateCloudCleanup.PromptContext {
        let local = await dictation?.promptContext(screen: screen)
        return DictateCloudCleanup.PromptContext(
            dictionary: dictionary,
            screen: screen,
            app: app,
            window: DictateSuperCleanupModel.windowContext(local?.windowTitle),
            recent: DictateSuperCleanupModel.recentContext(local?.recent ?? []),
            field: DictateSuperCleanupModel.fieldContext(local?.field)
        )
    }

    /// Opens the Modal Gemma socket at key-down so the GPU restores while the
    /// user speaks; the context follows once the screen is read. Skipped
    /// unless this dictation will use it.
    private static func startModalGemmaIfNeeded(
        screenContext: Task<DictateScreenContext.Snapshot?, Never>?,
        dictation: DictateDictationContext?
    ) {
        let preferences = DictatePreferences.shared
        guard preferences.cleanupActive,
              preferences.cleanupModel == .modalGemma,
              preferences.isCleanupEnabled(for: preferences.provider) else {
            DictateModalGemmaSession.endCurrent(reason: "not used")
            return
        }
        let token = DictateModalProxyToken(
            id: preferences.modalProxyToken(.id).trimmingCharacters(in: .whitespacesAndNewlines),
            secret: preferences.modalProxyToken(.secret).trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard !token.id.isEmpty, !token.secret.isEmpty else {
            SuperLog.warning("Dictate Modal Gemma unavailable; no Modal proxy token in settings; the raw transcript will be pasted")
            DictateModalGemmaSession.endCurrent(reason: "no token")
            return
        }
        let targetApp = NSWorkspace.shared.frontmostApplication?.localizedName
        let dictionary = preferences.cleanupDictionaryTerms
        let context = Task.detached(priority: .userInitiated) { () -> DictateSuperCleanupModel.PromptContext in
            let screen = await screenContext?.value?.text
            return await dictation?.promptContext(screen: screen)
                ?? DictateSuperCleanupModel.PromptContext(app: targetApp, dictionary: dictionary, screen: screen)
        }
        DictateModalGemmaSession.scheduleStart(context: context, token: token)
    }

    /// Preloads offline mode's model while recording runs, so a cold first
    /// hold still overlaps the load with speech. The offline fallback's model
    /// is not preloaded here; see `warmOfflineFallback(reason:)`.
    private func ensureLocalTranscriptionIfNeeded(holdID: UUID) {
        let preferences = DictatePreferences.shared
        guard preferences.provider == .localParakeet else { return }
        localRecording = (holdID, preferences.parakeetModelID)
        Self.beginLocalResidency(modelID: preferences.parakeetModelID, id: holdID)
        Task { await Self.ensureLocalReady(modelID: preferences.parakeetModelID) }
        startCohereWarmup(holdID: holdID)
    }

    /// Keep the GPU clocks up while the user speaks using short encoder-only
    /// pulses (~3 ms when warm), starting immediately at key-down and stopping
    /// at physical release before final inference.
    private func startCohereWarmup(holdID: UUID) {
        stopCohereWarmup()
        guard let (localID, modelID) = localRecording, localID == holdID,
              let model = DictateCohereModel(rawValue: modelID),
              DictateCohereFiles.isInstalled(model) else { return }
        cohereWarmupTask = Task { [weak self] in
            var warmed = 0
            defer {
                if warmed > 0 {
                    SuperLog.info("Dictate Cohere recording warmup; model=\(model.rawValue); mode=encoder-pulse; pulses=\(warmed)")
                }
            }
            while !Task.isCancelled, let self, activeHoldID == holdID, releaseGraceStartedAt == nil {
                do {
                    if try await DictateCohere.backend(model).warm() { warmed += 1 }
                    guard !Task.isCancelled, activeHoldID == holdID, releaseGraceStartedAt == nil else { break }
                    try await Task.sleep(for: .milliseconds(200))
                } catch is CancellationError {
                    break
                } catch {
                    SuperLog.warning("Dictate Cohere warmup failed; model=\(model.rawValue); error=\(error.localizedDescription)")
                    break
                }
            }
        }
    }

    private func stopCohereWarmup() {
        cohereWarmupTask?.cancel()
        cohereWarmupTask = nil
    }

    private func endLocalTranscriptionRecording() {
        guard let (id, modelID) = localRecording else { return }
        localRecording = nil
        Self.endLocalResidency(modelID: modelID, id: id)
    }

    /// Starts loading the offline fallback's model (and its local cleanup)
    /// only once the cloud looks unlikely to answer: no network at key-down,
    /// a failed connection warmup, a dropped live stream, or no transcript
    /// shortly after release. Held until this dictation is done, then
    /// released, so ordinary online dictations never load it.
    private func warmOfflineFallback(reason: String) {
        guard offlineFallbackWarmup == nil,
              activeHoldID != nil || isProcessingTranscription,
              let fallback = DictatePreferences.shared.offlineFallbackConfiguration() else { return }
        let id = UUID()
        offlineFallbackWarmup = (id, fallback.modelID)
        SuperLog.info("Dictate warming offline fallback; model=\(fallback.modelID); reason=\(reason)")
        Self.beginLocalResidency(modelID: fallback.modelID, id: id)
        Task { await Self.ensureLocalReady(modelID: fallback.modelID) }
        Self.warmLocalCleanup(for: fallback)
    }

    private func releaseOfflineFallbackWarmup() {
        offlineFallbackTimer?.cancel()
        offlineFallbackTimer = nil
        guard let (id, modelID) = offlineFallbackWarmup else { return }
        offlineFallbackWarmup = nil
        Self.endLocalResidency(modelID: modelID, id: id)
    }

    // Shared by offline mode and the offline fallback.

    private static func beginLocalResidency(modelID: String, id: UUID) {
        if let model = DictateCohereModel(rawValue: modelID) {
            DictateCohere.backend(model).beginRecording(id: id)
            return
        }
        switch modelID {
        case DictateProviderCatalog.graniteLocal.id: DictateGranite.shared.beginRecording(id: id)
        case DictateProviderCatalog.phononLocal.id: DictatePhonon.shared.beginRecording(id: id)
        case DictateProviderCatalog.barkProLocal.id: DictateBark.shared.beginRecording(id: id)
        default: DictateParakeetServer.shared.beginRecording(id: id)
        }
    }

    private static func endLocalResidency(modelID: String, id: UUID) {
        if let model = DictateCohereModel(rawValue: modelID) {
            DictateCohere.backend(model).endRecording(id: id)
            return
        }
        switch modelID {
        case DictateProviderCatalog.graniteLocal.id: DictateGranite.shared.endRecording(id: id)
        case DictateProviderCatalog.phononLocal.id: DictatePhonon.shared.endRecording(id: id)
        case DictateProviderCatalog.barkProLocal.id: DictateBark.shared.endRecording(id: id)
        default: DictateParakeetServer.shared.endRecording(id: id)
        }
    }

    private static func ensureLocalReady(modelID: String) async {
        if let model = DictateCohereModel(rawValue: modelID) {
            await DictateCohere.backend(model).prepareIfInstalled()
            return
        }
        switch modelID {
        case DictateProviderCatalog.graniteLocal.id: try? await DictateGranite.shared.ensureReady()
        case DictateProviderCatalog.phononLocal.id: try? await DictatePhonon.shared.ensureReady()
        case DictateProviderCatalog.barkProLocal.id: try? await DictateBark.shared.ensureReady()
        default: await DictateParakeetServer.shared.ensureReady()
        }
    }

    /// Pays the target app's accessibility opt-in plus its tree-settle
    /// sleep while recording runs, so insertion after transcription finds
    /// a warm tree. Redundant with the insertion-time call by design: the
    /// checker gates repeats per app.
    private func warmPasteTargetAccessibility() {
        accessibilityWarmupTask?.cancel()
        accessibilityWarmupTask = Task { @MainActor [weak self] in
            await self?.textInserter.warmPasteTargetAccessibility()
        }
    }

    private func warmTranscriptionConnection() {
        let provider = DictatePreferences.shared.provider
        // On-device: nothing to connect to.
        guard provider != .apple && !provider.isLocal else { return }
        let startedAt = CACurrentMediaTime()
        if let lastConnectionWarmup,
           lastConnectionWarmup.provider == provider,
           startedAt - lastConnectionWarmup.startedAt < 15 { return }
        connectionWarmupTask?.cancel()
        lastConnectionWarmup = (provider, startedAt)
        let microsoftMAITarget = DictatePreferences.shared.microsoftMAITarget
        connectionWarmupTask = Task { [weak self] in
            let succeeded = await DictateTranscriptionClient.warmConnection(
                provider: provider,
                microsoftMAITarget: microsoftMAITarget
            )
            guard !Task.isCancelled else { return }
            SuperLog.info("Dictate connection warmup; provider=\(provider.rawValue); succeeded=\(succeeded); milliseconds=\(Self.millisecondsDescription(CACurrentMediaTime() - startedAt))")
            if !succeeded {
                self?.warmOfflineFallback(reason: "connection warmup failed")
            }
        }
    }

    private func finishCurrentHold() {
        // Latency starts at the physical release, before the toggle grace;
        // a hands-free session ends on the press itself.
        let processingStartedAt = releaseGraceStartedAt ?? CACurrentMediaTime()
        stopCohereWarmup()
        releaseGraceStartedAt = nil
        // A hold that ends before the Modal wake delay never wakes the GPU.
        if DictateModalGemmaSession.current == nil {
            DictateModalGemmaSession.endCurrent(reason: "released before wake")
        }
        defer {
            endLocalTranscriptionRecording()
            if transcriptionID == nil {
                releaseOfflineFallbackWarmup()
                discardClipboardPreparation()
                DictateModalGemmaSession.endCurrent(reason: "hold ended without a transcription")
            }
            syncActivityFile()
        }
        guard activeHoldID != nil
                || capturingHoldID != nil
                || startTask != nil
                || audioCapture.isCapturing
                || indicatorPresenter.isPresented else { return }
        let shouldProcess = DictateCompletionPolicy.shouldProcess(
            activeHoldID: activeHoldID,
            capturingHoldID: capturingHoldID,
            captureIsActive: audioCapture.isCapturing,
            microphoneIsAuthorized: AVCaptureDevice.authorizationStatus(for: .audio)
                == .authorized
        )
        let configuration = shouldProcess
            ? DictatePreferences.shared.configuration()
            : nil
        activeHoldID = nil
        capturingHoldID = nil
        startTask?.cancel()
        startTask = nil
        // Claimed here so every early return below aborts the stream instead
        // of orphaning an upload the server would wait on until timeout.
        let liveUpload = assemblyAILiveUpload
        assemblyAILiveUpload = nil
        let realtime = realtimeStream
        realtimeStream = nil
        let appleSpeech = appleSpeechStream
        appleSpeechStream = nil
        let localChunks = self.localChunks
        self.localChunks = nil
        let releaseSpeculation = self.releaseSpeculation
        self.releaseSpeculation = nil
        let screenContext = screenContextTask
        screenContextTask = nil
        let dictation = dictationContext
        dictationContext = nil
        let targetApp = targetAppName
        targetAppName = nil
        guard shouldProcess, var configuration else {
            liveUpload?.cancel()
            realtime?.cancel()
            appleSpeech?.cancel()
            localChunks?.cancel()
            releaseSpeculation?.cancel()
            audioCapture.stopAndDiscard()
            indicatorPresenter.dismiss()
            SuperLog.info("Dictate ended without a valid recording")
            return
        }
        let teardownStartedAt = CACurrentMediaTime()
        guard let recording = audioCapture.stopAndTakeRecording(),
              !recording.isEmpty else {
            liveUpload?.cancel()
            realtime?.cancel()
            appleSpeech?.cancel()
            localChunks?.cancel()
            releaseSpeculation?.cancel()
            indicatorPresenter.dismiss()
            SuperLog.info("Dictate ended without recorded samples")
            return
        }
        // Capture has stopped, so the tap has delivered its last buffer:
        // flush it and send the finish command now, so the tail transcribes
        // while the WAV prepares instead of after.
        realtime?.endAudio()
        appleSpeech?.endAudio()
        accessibilityWarmupTask?.cancel()
        accessibilityWarmupTask = nil
        SuperLog.info(
            "Dictate hold teardown; stopMilliseconds=\(Self.millisecondsDescription(CACurrentMediaTime() - teardownStartedAt))"
        )
        let handoffStartedAt = CACurrentMediaTime()
        guard recording.captureIsComplete, !recording.hasCaptureError else {
            liveUpload?.cancel()
            realtime?.cancel()
            appleSpeech?.cancel()
            localChunks?.cancel()
            releaseSpeculation?.cancel()
            Self.discard(recording)
            reportCaptureFailure(DictateAudioCaptureError.captureStorageFailed)
            indicatorPresenter.dismiss()
            return
        }
        // Sync streams live only within the server deadline budget; longer
        // recordings finalize a stream the server would 504 on arrival, so
        // they go single-POST instead of paying for a doomed upload.
        // Dictation live uploads stop at 120 seconds; longer recordings go
        // straight to the 20-minute finished-recording `/v1/transcribe` route.
        let streamableUpload: DictateAssemblyAILiveUpload?
        if configuration.provider == .assemblyAISync,
           !DictateAssemblyAISync.streamsLive(audioDuration: recording.duration) {
            liveUpload?.cancel()
            SuperLog.info(
                "Dictate live upload skipped; recording exceeds the Sync stream budget"
            )
            streamableUpload = nil
        } else if configuration.provider == .assemblyAI,
                  liveUpload?.didExceedLiveCap == true
                    || recording.duration > DictateAssemblyAILiveUpload.maximumStreamedDuration {
            liveUpload?.cancel()
            SuperLog.info(
                "Dictate live upload exceeded the 120 s limit; falling back to finished-recording endpoint"
            )
            streamableUpload = nil
        } else {
            streamableUpload = liveUpload
            // Close the multipart body now so AssemblyAI finishes transcribing
            // and rewriting while the fallback WAV and clipboard prepare.
            streamableUpload?.endAudio()
        }
        let keepInClipboard = DictatePreferences.shared.copyTranscriptToClipboard
        let offlineFallback = DictatePreferences.shared.offlineFallbackConfiguration()
        if let dictation,
           DictatePreferences.shared.saveDictationsForTraining,
           DictatePreferences.shared.saveDictationAudio {
            do {
                dictation.recordOriginalAudio(try recording.retainOriginalAudio())
            } catch {
                SuperLog.warning("Dictate original audio could not be retained; error=\(error.localizedDescription)")
            }
        }
        let indicatorStartedAt = CACurrentMediaTime()
        indicatorPresenter.beginProcessing()
        let indicatorDuration = CACurrentMediaTime() - indicatorStartedAt
        let cueStartedAt = CACurrentMediaTime()
        DictateRecordingCue.playSuccess()
        let cueDuration = CACurrentMediaTime() - cueStartedAt
        startTranscription(
            processingStartedAt: processingStartedAt,
            handoffStartedAt: handoffStartedAt,
            indicatorDuration: indicatorDuration,
            cueDuration: cueDuration,
            recording: recording,
            configuration: configuration,
            keepInClipboard: keepInClipboard,
            offlineFallback: offlineFallback,
            liveUpload: streamableUpload,
            realtimeStream: realtime,
            appleSpeechStream: appleSpeech,
            localChunks: localChunks,
            releaseSpeculation: releaseSpeculation,
            screenContext: screenContext,
            dictation: dictation,
            targetApp: targetApp
        )
    }

    private func reportCaptureFailure(_ error: DictateAudioCaptureError) {
        let failure = DictateOperationFailure(error)
        DictatePreferences.shared.setRuntimeError(failure)
        SuperLog.error("Dictate capture failed; error=\(failure.message)")
        NSSound.beep()
    }

    private func cancelCurrentHold(immediate: Bool = false) {
        defer {
            endLocalTranscriptionRecording()
            syncActivityFile()
        }
        stopCohereWarmup()
        guard activeHoldID != nil
                || capturingHoldID != nil
                || startTask != nil
                || transcriptionTask != nil
                || transcriptionID != nil
                || audioCapture.isCapturing
                || indicatorPresenter.isPresented else { return }
        activeHoldID = nil
        capturingHoldID = nil
        startTask?.cancel()
        startTask = nil
        cancelTranscription()
        assemblyAILiveUpload?.cancel()
        assemblyAILiveUpload = nil
        realtimeStream?.cancel()
        realtimeStream = nil
        appleSpeechStream?.cancel()
        appleSpeechStream = nil
        localChunks?.cancel()
        localChunks = nil
        cancelReleaseSpeculation(reason: "hold cancelled")
        releaseGraceStartedAt = nil
        screenContextTask?.cancel()
        screenContextTask = nil
        dictationContext = nil
        targetAppName = nil
        accessibilityWarmupTask?.cancel()
        accessibilityWarmupTask = nil
        audioCapture.stopAndDiscard()
        if immediate {
            indicatorPresenter.dismissImmediately()
        } else {
            indicatorPresenter.dismiss()
        }
        SuperLog.info("Dictate microphone capture discarded")
    }

    private func startTranscription(
        processingStartedAt: TimeInterval,
        handoffStartedAt: TimeInterval,
        indicatorDuration: TimeInterval,
        cueDuration: TimeInterval,
        recording: DictateAudioAccumulator.SealedCapture,
        configuration: DictateProviderConfiguration,
        keepInClipboard: Bool,
        offlineFallback: DictateProviderConfiguration?,
        liveUpload: DictateAssemblyAILiveUpload? = nil,
        realtimeStream: DictateRealtimeStream? = nil,
        appleSpeechStream: DictateAppleSpeechStream? = nil,
        localChunks: (any DictateLocalAudioSession)? = nil,
        releaseSpeculation: DictateReleaseSpeculation? = nil,
        screenContext: Task<DictateScreenContext.Snapshot?, Never>? = nil,
        dictation: DictateDictationContext? = nil,
        targetApp: String? = nil
    ) {
        let operationID = UUID()
        // Set once the provider's transcript is in, so cleanup time never
        // counts as "the cloud isn't answering".
        let transcriptArrived = DictateOnceFlag()
        transcriptionID = operationID
        let uploadMode: String
        switch configuration.provider {
        case .assemblyAI, .assemblyAISync:
            uploadMode = liveUpload != nil ? "live" : "single"
        case .cartesia, .microsoftMAI, .mistral, .fishAudio, .elevenLabs, .gemini, .assemblyAIRealtime:
            uploadMode = realtimeStream != nil ? "websocket" : "single"
        case .apple:
            uploadMode = appleSpeechStream != nil ? "on-device-stream" : "on-device-file"
        case .localParakeet:
            uploadMode = localChunks != nil ? "on-device-blocks" : "on-device-file"
        default:
            uploadMode = "single"
        }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            var preparedAudio: DictatePreparedAudio?
            var prepareDuration: TimeInterval = 0
            var networkDuration: TimeInterval = 0
            // Writes this dictation's WAV to Saved recordings at key-up,
            // alongside the request; yields its id once it is on disk.
            var savedRecording: Task<UUID?, Never>?
            // A network-type failure happened, so the saved copy is retried
            // in the background if this dictation doesn't go through.
            var hitTransientFailure = false

            // Preserve capped audio before preparation can consume it, even
            // if this task was cancelled or provider configuration is invalid.
            // This backup is independent of the training-data preferences.
            if recording.limitReached {
                do {
                    let url = try DictateAudioRecovery.save(recording, id: dictation?.id ?? operationID)
                    await SuperLog.info("Dictate recording backup saved; path=\(url.path)")
                } catch {
                    await MainActor.run {
                        SuperLog.error("Dictate recording backup failed; error=\(error.localizedDescription)")
                        DictatePreferences.shared.setRuntimeError(DictateOperationFailure(error))
                        NSSound.beep()
                    }
                }
            }

            do {
                try Task.checkCancellation()
                if configuration.provider.requiresAPIKey {
                    guard !configuration.apiKey.isEmpty else {
                        throw DictateTranscriptionError.missingAPIKey(configuration.provider)
                    }
                }
                guard !configuration.modelID.isEmpty else {
                    throw DictateTranscriptionError.missingModel(configuration.provider)
                }
                let prepareStartedAt = CACurrentMediaTime()
                do {
                    preparedAudio = try await recording.prepare()
                } catch {
                    prepareDuration = max(0, CACurrentMediaTime() - prepareStartedAt)
                    liveUpload?.cancel()
                    realtimeStream?.cancel()
                    appleSpeechStream?.cancel()
                    localChunks?.cancel()
                    releaseSpeculation?.cancel()
                    throw error
                }
                prepareDuration = max(0, CACurrentMediaTime() - prepareStartedAt)

                guard let preparedAudio else {
                    throw DictateAudioProcessorError.invalidAudio
                }
                dictation?.recordAudio(preparedAudio)
                // Every dictation is on disk before (and whatever) the
                // provider answers; the write never delays the request.
                let savedID = dictation?.id ?? operationID
                var requestConfiguration = configuration
                requestConfiguration.recordingID = savedID
                savedRecording = Task.detached(priority: .utility) {
                    await Self.saveRecording(preparedAudio, id: savedID, configuration: configuration)
                }
                try Task.checkCancellation()
                await self?.prepareClipboardForTranscription(operationID: operationID)
                let networkStartedAt = CACurrentMediaTime()
                var transcript: String
                var alreadyCleanedUp = false
                do {
                    if configuration.provider == .localParakeet,
                       let early = await Self.releaseSpeculationResult(
                           releaseSpeculation,
                           blocks: localChunks,
                           preparedAudio: preparedAudio
                       ) {
                        transcript = early
                        alreadyCleanedUp = true
                    } else {
                        transcript = try await Self.transcribeWithProvider(
                            preparedAudio: preparedAudio,
                            configuration: requestConfiguration,
                            liveUpload: liveUpload,
                            realtimeStream: realtimeStream,
                            appleSpeechStream: appleSpeechStream,
                            localChunks: localChunks
                        )
                    }
                    transcriptArrived.set()
                    if configuration.provider == .localParakeet,
                       DictateCohereModel(rawValue: configuration.modelID) != nil {
                        let elapsed = Int(max(0, CACurrentMediaTime() - processingStartedAt) * 1000)
                        await SuperLog.info("Dictate Cohere release to transcript; recording=\(savedID); model=\(configuration.modelID); speculated=\(alreadyCleanedUp); milliseconds=\(elapsed)")
                    }
                    if !alreadyCleanedUp {
                        transcript = await Self.cleanUpIfEnabled(
                            transcript,
                            configuration: configuration,
                            screenContext: screenContext,
                            dictation: dictation,
                            targetApp: targetApp
                        )
                    }
                } catch {
                    networkDuration = max(0, CACurrentMediaTime() - networkStartedAt)
                    liveUpload?.cancel()
                    realtimeStream?.cancel()
                    appleSpeechStream?.cancel()
                    localChunks?.cancel()
                    releaseSpeculation?.cancel()
                    // Offline fallback: the cloud was unreachable and the
                    // user opted into on-device transcription. The prepared
                    // WAV is ready, so retry locally instead of failing.
                    if let transcriptionError = error as? DictateTranscriptionError,
                       transcriptionError.isOfflineFallbackTrigger,
                       configuration.provider != .localParakeet,
                       let offlineFallback {
                        SuperLog.warning(
                            "Dictate cloud unreachable; falling back to on-device transcription; model=\(offlineFallback.modelID)"
                        )
                        do {
                            // The same on-device path offline mode uses.
                            var fallback = offlineFallback
                            fallback.recordingID = savedID
                            transcript = try await Self.transcribeWithProvider(
                                preparedAudio: preparedAudio,
                                configuration: fallback
                            )
                            // Cleaned up as an offline-mode dictation would be.
                            transcript = await Self.cleanUpIfEnabled(
                                transcript,
                                configuration: offlineFallback,
                                screenContext: screenContext,
                                dictation: dictation,
                                targetApp: targetApp
                            )
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            // Report the root cause (no internet), not the
                            // fallback's failure.
                            throw transcriptionError
                        }
                    } else if Self.isTransientTranscriptionFailure(error) {
                        // The recording is already saved, so if these retries
                        // fail, Escape is pressed or Super quits, it is retried.
                        hitTransientFailure = true
                        transcript = try await Self.retryTransientFailure(
                            error,
                            preparedAudio: preparedAudio,
                            configuration: configuration
                        )
                        transcriptArrived.set()
                        transcript = await Self.cleanUpIfEnabled(
                            transcript,
                            configuration: configuration,
                            screenContext: screenContext,
                            dictation: dictation,
                            targetApp: targetApp
                        )
                    } else {
                        throw error
                    }
                }
                networkDuration = max(0, CACurrentMediaTime() - networkStartedAt)
                try Task.checkCancellation()

                let trimmedTranscript = transcript.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                guard !trimmedTranscript.isEmpty else {
                    throw DictateTranscriptionError.emptyTranscript(
                        configuration.provider
                    )
                }
                let metrics = DictateTranscriptionMetrics(
                    originalDuration: recording.duration,
                    trimmedDuration: preparedAudio.processedDuration,
                    encodedByteCount: preparedAudio.bytes,
                    transcriptCharacterCount: trimmedTranscript.count,
                    prepareDuration: prepareDuration,
                    networkDuration: networkDuration,
                    processingStartedAt: processingStartedAt
                )
                try Task.checkCancellation()
                await self?.transcriptionSucceeded(
                    operationID: operationID,
                    transcript: trimmedTranscript,
                    configuration: configuration,
                    keepInClipboard: keepInClipboard,
                    metrics: metrics,
                    dictation: dictation,
                    screenContext: screenContext
                )
                // After the paste, so the save never delays it.
                if let id = await savedRecording?.value {
                    await DictateSavedRecordings.shared.markTranscribed(id, text: trimmedTranscript)
                }
            } catch is CancellationError {
                liveUpload?.cancel()
                realtimeStream?.cancel()
                appleSpeechStream?.cancel()
                localChunks?.cancel()
                releaseSpeculation?.cancel()
                let metrics = DictateTranscriptionMetrics(
                    originalDuration: recording.duration,
                    trimmedDuration: preparedAudio?.processedDuration,
                    encodedByteCount: preparedAudio?.bytes,
                    transcriptCharacterCount: nil,
                    prepareDuration: prepareDuration,
                    networkDuration: networkDuration,
                    processingStartedAt: processingStartedAt
                )
                if let id = await savedRecording?.value {
                    if hitTransientFailure {
                        // Discarded while waiting on the network: the saved
                        // copy keeps retrying in the background.
                        await DictateSavedRecordings.shared.markPending(
                            id, error: "Discarded while waiting for the connection."
                        )
                    } else {
                        // Kept anyway, in case Escape was a slip.
                        await DictateSavedRecordings.shared.markFailed(id, error: "Discarded with Escape.")
                    }
                }
                await self?.transcriptionCancelled(
                    operationID: operationID,
                    configuration: configuration,
                    metrics: metrics
                )
            } catch {
                liveUpload?.cancel()
                realtimeStream?.cancel()
                appleSpeechStream?.cancel()
                localChunks?.cancel()
                releaseSpeculation?.cancel()
                var failure = DictateOperationFailure(
                    error,
                    redacting: configuration.apiKey
                )
                // The audio is already in Settings → Dictate → Saved
                // recordings; network-type failures retry by themselves.
                let transient = hitTransientFailure || Self.isTransientTranscriptionFailure(error)
                var kept = false
                if let id = await savedRecording?.value {
                    if transient {
                        await DictateSavedRecordings.shared.markPending(id, error: failure.message)
                        kept = true
                    } else if let preparedAudio, Self.shouldKeepFailedRecording(error, audio: preparedAudio) {
                        await DictateSavedRecordings.shared.markFailed(id, error: failure.message)
                        kept = true
                    } else {
                        await DictateSavedRecordings.shared.discard(id)
                    }
                }
                if kept {
                    failure = DictateOperationFailure(message: failure.message + (transient
                        ? " The recording is saved and Super will retry it when the connection is back."
                        : " The recording is saved in Settings → Dictate."))
                }
                let metrics = DictateTranscriptionMetrics(
                    originalDuration: recording.duration,
                    trimmedDuration: preparedAudio?.processedDuration,
                    encodedByteCount: preparedAudio?.bytes,
                    transcriptCharacterCount: nil,
                    prepareDuration: prepareDuration,
                    networkDuration: networkDuration,
                    processingStartedAt: processingStartedAt
                )
                await self?.transcriptionFailed(
                    operationID: operationID,
                    failure: failure,
                    configuration: configuration,
                    metrics: metrics
                )
            }
        }
        transcriptionTask = task
        let monitorStartedAt = CACurrentMediaTime()
        refreshMonitor()
        let monitorDuration = CACurrentMediaTime() - monitorStartedAt
        let handoffDuration = CACurrentMediaTime() - handoffStartedAt
        SuperLog.info(
            "Dictate transcription processing began; provider=\(configuration.provider.rawValue); model=\(Self.logValue(configuration.modelID)); format=wav; preparation=incremental; upload=\(uploadMode); originalDurationSeconds=\(Self.durationDescription(recording.duration)); handoffMilliseconds=\(Self.millisecondsDescription(handoffDuration)); indicatorMilliseconds=\(Self.millisecondsDescription(indicatorDuration)); cueMilliseconds=\(Self.millisecondsDescription(cueDuration)); monitorMilliseconds=\(Self.millisecondsDescription(monitorDuration))"
        )
        // "Feels like it's not gonna work": no transcript soon after release.
        if offlineFallback != nil {
            offlineFallbackTimer?.cancel()
            offlineFallbackTimer = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.offlineFallbackWarmupDelay))
                guard !Task.isCancelled, !transcriptArrived.isSet,
                      let self, transcriptionID == operationID else { return }
                warmOfflineFallback(reason: "no transcript \(Self.offlineFallbackWarmupDelay) s after release")
            }
        }
    }

    /// How long after release, with no provider transcript yet (cleanup
    /// time excluded), the offline fallback
    /// starts loading in case it is needed.
    private static let offlineFallbackWarmupDelay = 2.5

    /// The provider dispatch for a finished recording. Live streams are
    /// optional: a retry (or a saved recording) passes none and gets each
    /// provider's single-request path.
    private static func transcribeWithProvider(
        preparedAudio: DictatePreparedAudio,
        configuration: DictateProviderConfiguration,
        liveUpload: DictateAssemblyAILiveUpload? = nil,
        realtimeStream: DictateRealtimeStream? = nil,
        appleSpeechStream: DictateAppleSpeechStream? = nil,
        localChunks: (any DictateLocalAudioSession)? = nil
    ) async throws -> String {
        switch configuration.provider {
        case .assemblyAISync:
            return try await transcribeSync(
                preparedAudio: preparedAudio,
                configuration: configuration,
                liveUpload: liveUpload
            )
        case .localParakeet:
            return try await transcribeLocal(
                preparedAudio: preparedAudio,
                modelID: configuration.modelID,
                dictionary: configuration.dictionary,
                recordingID: configuration.recordingID,
                blocks: localChunks
            )
        case .apple:
            return try await transcribeAppleWithFileFallback(
                preparedAudio: preparedAudio,
                configuration: configuration,
                liveStream: appleSpeechStream
            )
        case .cartesia, .microsoftMAI, .mistral, .fishAudio, .elevenLabs, .gemini, .assemblyAIRealtime:
            return try await transcribeRealtimeWithBatchFallback(
                preparedAudio: preparedAudio,
                configuration: configuration,
                liveStream: realtimeStream
            )
        default:
            return try await transcribeWithLiveFallback(
                preparedAudio: preparedAudio,
                configuration: configuration,
                liveUpload: liveUpload
            )
        }
    }

    /// Failures a later attempt can fix: no connection, a dropped or slow
    /// one, or a provider that is briefly overloaded.
    nonisolated static func isTransientTranscriptionFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let error = error as? DictateTranscriptionError {
            switch error {
            case .networkUnavailable, .networkFailure, .timedOut, .serviceUnavailable, .rateLimited:
                return true
            case let .httpFailure(_, statusCode):
                return statusCode >= 500
            default:
                return false
            }
        }
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed,
                 .internationalRoamingOff, .dataNotAllowed, .callIsActive:
                return true
            default:
                return false
            }
        }
        return false
    }

    /// A blank transcript of a short tap is almost always silence; everything
    /// else is worth keeping.
    nonisolated private static func shouldKeepFailedRecording(
        _ error: Error,
        audio: DictatePreparedAudio
    ) -> Bool {
        guard !audio.data.isEmpty else { return false }
        if let error = error as? DictateTranscriptionError,
           case .emptyTranscript = error,
           audio.processedDuration < 3 {
            return false
        }
        return true
    }

    /// Writes the prepared WAV to Saved recordings as "transcribing". Never
    /// throws: a failed save is logged and the dictation goes on as usual.
    nonisolated private static func saveRecording(
        _ audio: DictatePreparedAudio,
        id: UUID,
        configuration: DictateProviderConfiguration
    ) async -> UUID? {
        do {
            let saved = try DictateSavedRecordings.write(
                wav: audio.data,
                id: id,
                durationSeconds: audio.processedDuration,
                provider: configuration.provider.displayName
            )
            await DictateSavedRecordings.shared.insert(saved)
            await SuperLog.info(
                "Dictate recording saved; id=\(id.uuidString); seconds=\(durationDescription(audio.processedDuration)); path=\(DictateSavedRecordings.audioURL(saved).path)"
            )
            return saved.id
        } catch {
            await SuperLog.error("Dictate recording save failed; error=\(error.localizedDescription)")
            return nil
        }
    }

    /// Short in-place retries while the pill still shows processing; a
    /// longer outage is left to the saved recording's background retries.
    private static func retryTransientFailure(
        _ error: Error,
        preparedAudio: DictatePreparedAudio,
        configuration: DictateProviderConfiguration
    ) async throws -> String {
        var lastError = error
        for (attempt, delay) in [1.0, 2.0, 4.0].enumerated() {
            try await Task.sleep(for: .seconds(delay))
            SuperLog.info(
                "Dictate retrying after network failure; provider=\(configuration.provider.rawValue); attempt=\(attempt + 1); lastError=\(DictateOperationFailure(lastError, redacting: configuration.apiKey).message)"
            )
            do {
                return try await transcribeWithProvider(
                    preparedAudio: preparedAudio,
                    configuration: configuration
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let retryError where isTransientTranscriptionFailure(retryError) {
                lastError = retryError
            }
        }
        throw lastError
    }

    /// Background retry of a saved recording with the current Dictate
    /// settings, cleaned up as a dictation would be (without screen context).
    static func transcribeSavedRecording(_ audio: DictatePreparedAudio) async throws -> String {
        let configuration = DictatePreferences.shared.configuration()
        let raw = try await transcribeWithProvider(preparedAudio: audio, configuration: configuration)
        return await cleanUpIfEnabled(raw, configuration: configuration)
    }

    /// Realtime fast path (Cartesia, Microsoft MAI, Mistral, Fish Audio): the socket has been
    /// transcribing since key-down and `endAudio()` already sent the finish
    /// command at key-up, so this only waits for the provider's answer. A
    /// failed or blank stream falls back to the provider's batch API with
    /// the finished WAV; a rejected key is surfaced instead.
    private static func transcribeRealtimeWithBatchFallback(
        preparedAudio: DictatePreparedAudio,
        configuration: DictateProviderConfiguration,
        liveStream: DictateRealtimeStream?
    ) async throws -> String {
        func batch() async throws -> String {
            try await DictateTranscriptionClient.transcribe(
                audioData: preparedAudio.data,
                format: preparedAudio.format,
                mimeType: preparedAudio.mimeType,
                configuration: configuration
            )
        }
        guard let liveStream else { return try await batch() }
        do {
            let transcript = try await liveStream.finish()
            guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                SuperLog.warning("Dictate realtime stream returned an empty transcript; provider=\(configuration.provider.rawValue); falling back to batch")
                return try await batch()
            }
            // Turn-based providers (Fish Audio) join commits with spaces.
            return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DictateTranscriptionError where error.isUnauthorized {
            throw error
        } catch {
            SuperLog.warning(
                "Dictate realtime stream failed; provider=\(configuration.provider.rawValue); falling back to batch; error=\(DictateOperationFailure(error).message)"
            )
            return try await batch()
        }
    }

    /// Apple fast path: the analyzer has been transcribing since key-down
    /// and `endAudio()` ended its input at key-up, so this only waits for
    /// the last results. A failed or blank stream retries on the finished
    /// WAV; language and model-download problems are surfaced instead,
    /// since the retry would hit them too.
    private static func transcribeAppleWithFileFallback(
        preparedAudio: DictatePreparedAudio,
        configuration: DictateProviderConfiguration,
        liveStream: DictateAppleSpeechStream?
    ) async throws -> String {
        func file() async throws -> String {
            try await DictateTranscriptionClient.transcribe(
                audioData: preparedAudio.data,
                format: preparedAudio.format,
                mimeType: preparedAudio.mimeType,
                configuration: configuration
            )
        }
        guard let liveStream else { return try await file() }
        do {
            let transcript = try await liveStream.finish()
            guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                SuperLog.warning("Dictate Apple speech stream returned an empty transcript; retrying on the recording")
                return try await file()
            }
            return transcript
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DictateAppleSpeechError where error.isTerminal {
            throw error
        } catch {
            SuperLog.warning(
                "Dictate Apple speech stream failed; retrying on the recording; error=\(DictateOperationFailure(error).message)"
            )
            return try await file()
        }
    }

    /// Optional LLM cleanup of a verbatim transcript with the picked model
    /// (S1-mini or Super Cleanup on this Mac, or Qwen3.8 27B on Groq or Cerebras with the
    /// dictionary and screen text), for models the catalog marks `.optional`. Every
    /// verbatim pipeline, cloud or on-device, cleans up only here. Any problem (switch off, model not ready, missing
    /// key, error, empty result) pastes the provider's text unchanged.
    private static func cleanUpIfEnabled(
        _ verbatim: String,
        configuration: DictateProviderConfiguration,
        screenContext: Task<DictateScreenContext.Snapshot?, Never>? = nil,
        dictation: DictateDictationContext? = nil,
        targetApp: String? = nil
    ) async -> String {
        let provider = configuration.provider
        guard DictateProviderCatalog.cleanup(provider: provider, modelID: configuration.modelID) == .optional else {
            return verbatim
        }
        // What was pasted and by which model, for the saved training example;
        // every early return pastes the raw text.
        var recorded = (cleaned: verbatim, model: "none")
        let cleanupStartedAt = CACurrentMediaTime()
        defer {
            dictation?.recordCleanup(
                raw: verbatim,
                cleaned: recorded.cleaned,
                model: recorded.model,
                milliseconds: Int((CACurrentMediaTime() - cleanupStartedAt) * 1000)
            )
        }
        // Full text, quoted and escaped onto one line, so raw and cleaned
        // dictations can be compared side by side in the log.
        SuperLog.info("Dictate raw transcript; provider=\(provider.rawValue); chars=\(verbatim.count); text=\(String(reflecting: verbatim))")
        let preferences = DictatePreferences.shared
        guard preferences.isCleanupEnabled(for: provider) else { return verbatim }
        let trimmed = verbatim.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return verbatim }
        let model = preferences.cleanupModel
        // Super Cleanup when a cloud cleanup hands it a short transcript.
        var usedModel = model
        let rewriteStartedAt = CACurrentMediaTime()
        let result: (text: String, details: String)
        do {
            if let service = model.service {
                if let local = await shortCleanupOnDevice(
                    trimmed,
                    provider: provider,
                    screenContext: screenContext,
                    dictation: dictation,
                    targetApp: targetApp
                ) {
                    result = local
                    usedModel = .superCleanup
                } else {
                    let apiKey = preferences.cleanupAPIKey(for: service).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !apiKey.isEmpty else {
                        SuperLog.warning("Dictate cleanup unavailable; provider=\(provider.rawValue); no \(service.displayName) API key; using raw text")
                        return verbatim
                    }
                    var screenText: String?
                    var screenDetails = "screenContext=off"
                    if let screenContext {
                        let (snapshot, waited) = await DictateScreenContext.awaitSnapshot(screenContext)
                        screenText = snapshot?.text
                        screenDetails = "screenContextChars=\(snapshot?.text.count ?? 0); screenContextWaitMilliseconds=\(waited); screenContextReady=\(snapshot != nil)"
                    }
                    let dictionary = preferences.cleanupDictionaryTerms
                    let prompt = preferences.cloudCleanupPrompt
                    let context = await cloudCleanupContext(
                        dictionary: dictionary,
                        screen: screenText,
                        app: targetApp,
                        dictation: dictation
                    )
                    // The exact prompt and message sent, logged once the reply is
                    // in; resolving the prompt again takes well under a millisecond.
                    defer {
                        SuperLog.info(
                            "Dictate cleanup request; provider=\(provider.rawValue); service=\(service.id); model=\(service.model); app=\(String(reflecting: targetApp ?? "")); system=\(String(reflecting: DictateCloudCleanup.resolvePrompt(prompt, context: context))); user=\(String(reflecting: DictateCloudCleanup.userMessage(trimmed)))"
                        )
                    }
                    let rewrite = try await DictateCloudCleanup.cleanup(
                        trimmed,
                        service: service,
                        prompt: prompt,
                        context: context,
                        apiKey: apiKey
                    )
                    result = (rewrite.text, "\(screenDetails); dictionaryTerms=\(dictionary.count); promptTokens=\(rewrite.promptTokens.map(String.init) ?? "unavailable"); cachedTokens=\(rewrite.cachedTokens.map(String.init) ?? "unavailable"); completionTokens=\(rewrite.completionTokens.map(String.init) ?? "unavailable"); serverMilliseconds=\(rewrite.serverMilliseconds.map(String.init) ?? "unavailable")")
                }
            } else if model == .modalGemma {
                guard let session = DictateModalGemmaSession.current,
                      let rewrite = await session.clean(trimmed) else {
                    // Also calls off a wake still waiting for its delay.
                    DictateModalGemmaSession.endCurrent(reason: "no cleanup for this release")
                    SuperLog.info("Dictate cleanup skipped; provider=\(provider.rawValue); model=\(model.rawValue); Modal worker not ready or no reply; using raw text")
                    return verbatim
                }
                if let number = DictateSuperCleanupNumbers.addedNumber(transcript: trimmed, cleaned: rewrite.text) {
                    SuperLog.warning("Dictate cleanup rejected; provider=\(provider.rawValue); model=\(model.rawValue); added number \(number) the transcript never said; using raw text")
                    return verbatim
                }
                result = (rewrite.text, "serverMilliseconds=\(rewrite.serverMilliseconds.map(String.init) ?? "unavailable"); promptTokens=\(rewrite.promptTokens.map(String.init) ?? "unavailable"); cachedTokens=\(rewrite.cachedTokens.map(String.init) ?? "unavailable"); completionTokens=\(rewrite.completionTokens.map(String.init) ?? "unavailable")")
            } else if model == .superCleanup {
                result = try await superCleanupRewrite(trimmed, screenContext: screenContext, dictation: dictation, targetApp: targetApp)
            } else if model == .superCleanupV11 {
                result = try await superCleanupRewrite(trimmed, screenContext: screenContext, dictation: dictation, targetApp: targetApp, useV11: true)
            } else {
                guard let s1BaseURL = DictateS1MiniServer.shared.baseURL else {
                    SuperLog.warning("Dictate cleanup unavailable; provider=\(provider.rawValue); S1-mini is not ready; using raw text")
                    return verbatim
                }
                let rewrite = try await DictateS1MiniRewriter(baseURL: s1BaseURL).rewrite(trimmed)
                result = (rewrite.text, "completionTokens=\(rewrite.completionTokens.map(String.init) ?? "unavailable"); tokensPerSecond=\(rewrite.tokensPerSecond.map { String(format: "%.0f", $0) } ?? "unavailable"); draftTokens=\(rewrite.draftTokens.map(String.init) ?? "none"); acceptedDraftTokens=\(rewrite.acceptedDraftTokens.map(String.init) ?? "none")")
            }
        } catch {
            SuperLog.warning(
                "Dictate cleanup failed; provider=\(provider.rawValue); model=\(model.rawValue); using raw text; error=\(DictateOperationFailure(error).message)"
            )
            return verbatim
        }
        SuperLog.info(
            "Dictate cleanup finished; provider=\(provider.rawValue); model=\(usedModel.rawValue); milliseconds=\(millisecondsDescription(max(0, CACurrentMediaTime() - rewriteStartedAt))); inputChars=\(trimmed.count); outputChars=\(result.text.count); \(result.details)"
        )
        let cleaned = result.text.isEmpty ? verbatim : result.text
        recorded = (cleaned, result.text.isEmpty ? "none" : usedModel.rawValue)
        SuperLog.info(
            "Dictate cleaned transcript; provider=\(provider.rawValue); model=\(usedModel.rawValue); chars=\(cleaned.count); keptRaw=\(result.text.isEmpty); text=\(String(reflecting: cleaned))"
        )
        return cleaned
    }

    /// Super Cleanup runs in this process and cannot be killed: a rewrite
    /// that hangs fails (the raw transcript or the cloud cleanup is used)
    /// instead of holding the dictation, and later dictations skip it at
    /// once until the stuck rewrite returns. The limit is about ten times
    /// the slowest load plus rewrite seen (6 s and 1.2 s).
    nonisolated private static let superCleanupGate = DictateWorkerStallGate(worker: "Super Cleanup")
    nonisolated private static let superCleanupV11Gate = DictateWorkerStallGate(worker: "Super Cleanup v11")
    nonisolated private static let superCleanupRewriteLimit: Duration = .seconds(60)

    /// Super Cleanup's rewrite with the dictation's context, as prefilled at
    /// key-down, and the details for the log.
    private static func superCleanupRewrite(
        _ trimmed: String,
        screenContext: Task<DictateScreenContext.Snapshot?, Never>?,
        dictation: DictateDictationContext?,
        targetApp: String?,
        useV11: Bool = false
    ) async throws -> (text: String, details: String) {
        let preferences = DictatePreferences.shared
        var screenText: String?
        var screenDetails = "screenContext=off"
        if let screenContext {
            let (snapshot, waited) = await DictateScreenContext.awaitSnapshot(screenContext)
            screenText = snapshot?.text
            screenDetails = "screenContextChars=\(snapshot?.text.count ?? 0); screenContextWaitMilliseconds=\(waited); screenContextReady=\(snapshot != nil)"
        }
        let dictionary = preferences.cleanupDictionaryTerms
        let promptContext = await dictation?.promptContext(screen: screenText)
            ?? DictateSuperCleanupModel.PromptContext(app: targetApp, dictionary: dictionary, screen: screenText)
        let rewrite = try await (useV11 ? superCleanupV11Gate : superCleanupGate).run(limit: superCleanupRewriteLimit) {
            useV11
                ? try await DictateSuperCleanupNanbeige.shared.rewrite(trimmed, context: promptContext)
                : try await DictateSuperCleanup.shared.rewrite(trimmed, context: promptContext)
        }
        return (rewrite.text, "app=\(String(reflecting: targetApp ?? "")); windowTitle=\(String(reflecting: promptContext.windowTitle ?? "")); \(screenDetails); fieldChars=\(promptContext.field?.count ?? 0); recentDictations=\(promptContext.recent.count); dictionaryTerms=\(promptContext.dictionary.count); promptTokens=\(rewrite.promptTokens); prefilledTokens=\(rewrite.prefilledTokens); completionTokens=\(rewrite.completionTokens); modelPasses=\(rewrite.modelPasses); draftTokens=\(rewrite.draftedTokens); acceptedDraftTokens=\(rewrite.acceptedDraftTokens); decodeMilliseconds=\(Int(rewrite.decodeMilliseconds))")
    }

    /// A short transcript would pay the cloud cleanup's whole prompt for a
    /// few words; Super Cleanup on this Mac cleans it up for free, and
    /// faster. Nil sends it to the cloud: too long, switched off, Super
    /// Cleanup not loaded yet, or its rewrite failed.
    private static func shortCleanupOnDevice(
        _ trimmed: String,
        provider: DictateProvider,
        screenContext: Task<DictateScreenContext.Snapshot?, Never>?,
        dictation: DictateDictationContext?,
        targetApp: String?
    ) async -> (text: String, details: String)? {
        guard DictatePreferences.shared.routesShortCleanupOnDevice,
              trimmed.count <= DictateCloudCleanup.onDeviceCharacterLimit else { return nil }
        // Asking a stuck actor whether it is loaded would wait behind it too.
        guard !superCleanupGate.isStuck, await DictateSuperCleanup.shared.isLoaded else {
            SuperLog.info("Dictate short cleanup sent to the cloud; provider=\(provider.rawValue); Super Cleanup is not loaded yet")
            return nil
        }
        do {
            return try await superCleanupRewrite(trimmed, screenContext: screenContext, dictation: dictation, targetApp: targetApp)
        } catch {
            SuperLog.warning("Dictate short cleanup on this Mac failed; provider=\(provider.rawValue); using the cloud cleanup; error=\(DictateOperationFailure(error).message)")
            return nil
        }
    }

    /// Finalizes a live AssemblyAI upload when one is in flight, falling back
    /// to the regular single POST for any live failure. Bodies cannot be
    /// replayed, but the finished WAV is ready, so the retry costs one
    /// extra request instead of the dictation.
    private static func transcribeWithLiveFallback(
        preparedAudio: DictatePreparedAudio,
        configuration: DictateProviderConfiguration,
        liveUpload: DictateAssemblyAILiveUpload?
    ) async throws -> String {
        guard configuration.provider == .assemblyAI, let liveUpload else {
            return try await DictateTranscriptionClient.transcribe(
                audioData: preparedAudio.data,
                format: preparedAudio.format,
                mimeType: preparedAudio.mimeType,
                configuration: configuration
            )
        }
        let modelID = configuration.modelID.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !modelID.isEmpty else {
            liveUpload.cancel()
            throw DictateTranscriptionError.missingModel(.assemblyAI)
        }
        guard modelID == DictateProviderCatalog.assemblyDictation.id else {
            liveUpload.cancel()
            throw DictateTranscriptionError.invalidModel(.assemblyAI)
        }
        do {
            let transcript = try await liveUpload.finish()
            SuperLog.info(
                "Dictate live upload finished; streamedDurationSeconds=\(durationDescription(liveUpload.streamedDuration))"
            )
            // prepare() already confirmed speech exists, so a blank live
            // result means the stream itself was faulty; the finished WAV
            // deserves one regular attempt instead of an empty dictation.
            guard !transcript.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty else {
                SuperLog.warning(
                    "Dictate live upload returned an empty transcript; falling back to single POST"
                )
                return try await DictateTranscriptionClient.transcribe(
                    audioData: preparedAudio.data,
                    format: preparedAudio.format,
                    mimeType: preparedAudio.mimeType,
                    configuration: configuration
                )
            }
            return transcript
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DictateTranscriptionError
            where error.isLiveUploadTerminal && !liveUpload.didExceedLiveCap {
            throw error
        } catch {
            if liveUpload.didExceedLiveCap {
                SuperLog.info(
                    "Dictate live upload exceeded the 120 s limit; falling back to finished-recording endpoint"
                )
            } else {
                SuperLog.warning(
                    "Dictate live upload failed; falling back to single POST; error=\(DictateOperationFailure(error).message)"
                )
            }
            return try await DictateTranscriptionClient.transcribe(
                audioData: preparedAudio.data,
                format: preparedAudio.format,
                mimeType: preparedAudio.mimeType,
                configuration: configuration
            )
        }
    }

    /// Sync pipeline: verbatim transcript from the chunked (or fallback
    /// single-POST) Sync upload; the shared cleanup runs after it. A Sync
    /// transport failure retries once against the Dictation endpoint before
    /// surfacing.
    private static func transcribeSync(
        preparedAudio: DictatePreparedAudio,
        configuration: DictateProviderConfiguration,
        liveUpload: DictateAssemblyAILiveUpload?
    ) async throws -> String {
        let modelID = configuration.modelID.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !modelID.isEmpty else {
            liveUpload?.cancel()
            throw DictateTranscriptionError.missingModel(.assemblyAISync)
        }
        guard modelID == DictateProviderCatalog.assemblySyncLocal.id else {
            liveUpload?.cancel()
            throw DictateTranscriptionError.invalidModel(.assemblyAISync)
        }
        let verbatim = try await transcribeSyncVerbatim(
            preparedAudio: preparedAudio,
            configuration: configuration,
            liveUpload: liveUpload
        )
        let trimmedVerbatim = verbatim.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmedVerbatim.isEmpty else {
            throw DictateTranscriptionError.emptyTranscript(.assemblyAISync)
        }
        return trimmedVerbatim
    }

    /// Verbatim Sync transcript with the same live-then-single fallback
    /// shape as the Dictation path. A Sync transport failure retries once
    /// against the Dictation endpoint (same key) before surfacing.
    private static func transcribeSyncVerbatim(
        preparedAudio: DictatePreparedAudio,
        configuration: DictateProviderConfiguration,
        liveUpload: DictateAssemblyAILiveUpload?
    ) async throws -> String {
        if let liveUpload {
            do {
                let transcript = try await liveUpload.finish()
                SuperLog.info(
                    "Dictate live upload finished; streamedDurationSeconds=\(durationDescription(liveUpload.streamedDuration))"
                )
                guard !transcript.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty else {
                    SuperLog.warning(
                        "Dictate live upload returned an empty transcript; falling back to single POST"
                    )
                    return try await singleSyncTranscript(
                        preparedAudio: preparedAudio,
                        configuration: configuration
                    )
                }
                return transcript
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as DictateTranscriptionError
                where error.isLiveUploadTerminal {
                throw error
            } catch {
                SuperLog.warning(
                    "Dictate live upload failed; falling back to single POST; error=\(DictateOperationFailure(error).message)"
                )
                return try await singleSyncTranscript(
                    preparedAudio: preparedAudio,
                    configuration: configuration
                )
            }
        }
        return try await singleSyncTranscript(
            preparedAudio: preparedAudio,
            configuration: configuration
        )
    }

    /// On-device pipeline: the selected local model's verbatim transcript;
    /// the shared cleanup runs after it. Used as a primary provider and as
    /// the offline fallback.
    private static func transcribeLocal(
        preparedAudio: DictatePreparedAudio,
        modelID: String,
        dictionary: [String] = [],
        recordingID: UUID? = nil,
        blocks: (any DictateLocalAudioSession)? = nil
    ) async throws -> String {
        if let blocks {
            if blocks.hasBlocks {
                do {
                    let transcript = try await blocks.finish()
                    if !transcript.isEmpty { return transcript }
                    SuperLog.warning("Dictate local blocks were empty; transcribing the whole recording")
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    SuperLog.warning(
                        "Dictate local block transcription failed; transcribing the whole recording; error=\(DictateOperationFailure(error).message)"
                    )
                }
            } else {
                // Short dictation: no block was cut, so the trimmed recording
                // transcribes exactly as before.
                blocks.cancel()
            }
        }
        do {
            var configuration = DictateProviderConfiguration(provider: .localParakeet, modelID: modelID, apiKey: "")
            configuration.dictionary = (blocks as? DictateGraniteStream)?.keywords ?? dictionary
            configuration.recordingID = recordingID
            return try await DictateTranscriptionClient.transcribe(
                audioData: preparedAudio.data,
                format: preparedAudio.format,
                mimeType: preparedAudio.mimeType,
                configuration: configuration
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            SuperLog.warning(
                "Dictate on-device transcription failed; error=\(DictateOperationFailure(error).message)"
            )
            throw error
        }
    }

    private static func singleSyncTranscript(        preparedAudio: DictatePreparedAudio,
        configuration: DictateProviderConfiguration
    ) async throws -> String {
        do {
            return try await DictateTranscriptionClient.transcribe(
                audioData: preparedAudio.data,
                format: preparedAudio.format,
                mimeType: preparedAudio.mimeType,
                configuration: configuration
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DictateTranscriptionError
            where error.isLiveUploadTerminal {
            // Wrong model or oversize audio: retrying elsewhere is pointless.
            throw error
        } catch {
            // Last resort: the Dictation endpoint with the same key.
            SuperLog.warning(
                "Dictate Sync request failed; retrying Dictation endpoint; error=\(DictateOperationFailure(error).message)"
            )
            var fallback = DictateProviderConfiguration(
                provider: .assemblyAI,
                modelID: DictateProviderCatalog.assemblyDictation.id,
                apiKey: configuration.apiKey
            )
            fallback.dictionary = configuration.dictionary
            fallback.assemblyAIRewriteMode = configuration.assemblyAIRewriteMode
            return try await DictateTranscriptionClient.transcribe(
                audioData: preparedAudio.data,
                format: preparedAudio.format,
                mimeType: preparedAudio.mimeType,
                configuration: fallback
            )
        }
    }

    /// Capture promised clipboard flavours while the user speaks. Insertion
    /// rechecks changeCount and recaptures if a copy happened during the hold.
    private func prepareClipboardForRecording(holdID: UUID) {
        guard activeHoldID == holdID else { return }
        discardClipboardPreparation()
        startClipboardPreparation()
    }

    private func prepareClipboardForTranscription(operationID: UUID) {
        guard transcriptionID == operationID, clipboardPreparationTask == nil else { return }
        // A completed capture is reused immediately. If the clipboard was
        // busy at key-down, retry now while the transcription is running.
        startClipboardPreparation()
    }

    private func startClipboardPreparation() {
        let preparationID = UUID()
        clipboardPreparationID = preparationID
        clipboardPreparationTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled,
                  clipboardPreparationID == preparationID else { return }
            await textInserter.prepare()
            guard clipboardPreparationID == preparationID else { return }
            clipboardPreparationTask = nil
            clipboardPreparationID = nil
        }
    }

    private func transcriptionSucceeded(
        operationID: UUID,
        transcript: String,
        configuration: DictateProviderConfiguration,
        keepInClipboard: Bool,
        metrics: DictateTranscriptionMetrics,
        dictation: DictateDictationContext? = nil,
        screenContext: Task<DictateScreenContext.Snapshot?, Never>? = nil
    ) async {
        guard transcriptionID == operationID else { return }
        var metrics = metrics
        let insertionStartedAt = CACurrentMediaTime()
        func recordForTraining(_ text: String, insertion: String) {
            guard let dictation else { return }
            DictateDictationLog.shared.recordPaste(
                text,
                context: dictation,
                provider: configuration.provider.rawValue,
                transcriptionModel: configuration.modelID,
                insertion: insertion,
                screen: screenContext
            )
        }
        let insertionOutcome: DictateTextInsertionOutcome

        do {
            insertionOutcome = try await textInserter.insert(
                transcript,
                keepInClipboard: keepInClipboard,
                commit: { [weak self] in
                    self?.transcriptionID == operationID
                },
                onPasteDispatched: { [weak self] in
                    guard let self,
                          transcriptionID == operationID else { return }
                    metrics.notePasteDispatched(
                        at: CACurrentMediaTime(), insertionStartedAt: insertionStartedAt
                    )
                    // Verification still owns the operation and clipboard;
                    // the indicator can settle once the paste is on its way.
                    indicatorPresenter.pasteDispatched()
                }
            )
        } catch is CancellationError {
            metrics.complete(
                at: CACurrentMediaTime(),
                insertionStartedAt: insertionStartedAt
            )
            let wasCurrent = transcriptionID == operationID
            if wasCurrent {
                finishTranscription(operationID: operationID)
            }
            SuperLog.info(
                "Dictate transcription cancelled during insertion; \(Self.logDescription(configuration: configuration, metrics: metrics))"
            )
            if wasCurrent {
                indicatorPresenter.dismiss()
            }
            return
        } catch {
            guard transcriptionID == operationID else { return }
            metrics.complete(
                at: CACurrentMediaTime(),
                insertionStartedAt: insertionStartedAt
            )
            let failure = DictateOperationFailure(error)
            finishTranscription(operationID: operationID)
            reportTranscriptionFailure(
                failure,
                configuration: configuration,
                metrics: metrics
            )
            return
        }
        guard transcriptionID == operationID else { return }
        metrics.complete(
            at: CACurrentMediaTime(),
            insertionStartedAt: insertionStartedAt
        )

        finishTranscription(operationID: operationID, syncActivity: false)
        switch insertionOutcome {
        case .inserted:
            DictatePreferences.shared.clearRuntimeError()
            recordForTraining(transcript, insertion: "inserted")
            SuperLog.info(
                "Dictate transcription succeeded; insertionOutcome=inserted; \(Self.logDescription(configuration: configuration, metrics: metrics))"
            )
        case let .copiedToClipboard(reason):
            recordForTraining(transcript, insertion: "clipboard")
            DictatePreferences.shared.setRuntimeErrorMessage(reason.message)
            SuperLog.warning(
                "Dictate transcription succeeded with clipboard fallback; insertionOutcome=clipboard-fallback; reason=\(reason.rawValue); \(Self.logDescription(configuration: configuration, metrics: metrics))"
            )
            NSSound.beep()
        }
        switch insertionOutcome {
        case .inserted:
            indicatorPresenter.dismiss()
        case .copiedToClipboard:
            indicatorPresenter.showCopied()
        }
        syncActivityFile()
    }

    private func transcriptionFailed(
        operationID: UUID,
        failure: DictateOperationFailure,
        configuration: DictateProviderConfiguration,
        metrics: DictateTranscriptionMetrics
    ) {
        guard transcriptionID == operationID else { return }
        var metrics = metrics
        metrics.complete(at: CACurrentMediaTime())
        finishTranscription(operationID: operationID)
        reportTranscriptionFailure(
            failure,
            configuration: configuration,
            metrics: metrics
        )
    }

    private func transcriptionCancelled(
        operationID: UUID,
        configuration: DictateProviderConfiguration,
        metrics: DictateTranscriptionMetrics
    ) {
        var metrics = metrics
        metrics.complete(at: CACurrentMediaTime())
        let wasCurrent = transcriptionID == operationID
        if wasCurrent {
            finishTranscription(operationID: operationID)
        }
        SuperLog.info(
            "Dictate transcription cancelled; \(Self.logDescription(configuration: configuration, metrics: metrics))"
        )
        if wasCurrent {
            indicatorPresenter.dismiss()
        }
    }

    private func reportTranscriptionFailure(
        _ failure: DictateOperationFailure,
        configuration: DictateProviderConfiguration,
        metrics: DictateTranscriptionMetrics
    ) {
        DictatePreferences.shared.setRuntimeError(failure)
        SuperLog.error(
            "Dictate transcription failed; \(Self.logDescription(configuration: configuration, metrics: metrics)); error=\(failure.message)"
        )
        NSSound.beep()
        indicatorPresenter.dismiss()
    }

    private func finishTranscription(operationID: UUID, syncActivity: Bool = true) {
        guard transcriptionID == operationID else { return }
        transcriptionID = nil
        transcriptionTask = nil
        releaseOfflineFallbackWarmup()
        discardClipboardPreparation()
        DictateModalGemmaSession.endCurrent(reason: "dictation finished")
        refreshMonitor()
        if syncActivity {
            syncActivityFile()
        }
    }

    private func cancelTranscription() {
        transcriptionID = nil
        let task = transcriptionTask
        transcriptionTask = nil
        task?.cancel()
        releaseOfflineFallbackWarmup()
        DictateModalGemmaSession.endCurrent(reason: "transcription cancelled")
        connectionWarmupTask?.cancel()
        connectionWarmupTask = nil
        lastConnectionWarmup = nil
        discardClipboardPreparation()
        refreshMonitor()
        syncActivityFile()
    }

    private func discardClipboardPreparation() {
        clipboardPreparationID = nil
        clipboardPreparationTask?.cancel()
        clipboardPreparationTask = nil
        textInserter.discardPreparedSnapshot()
    }

    private var isProcessingTranscription: Bool {
        transcriptionID != nil || transcriptionTask != nil
    }

    private var currentActivityPhase: String? {
        if activeHoldID != nil || capturingHoldID != nil {
            return "recording"
        }
        if isProcessingTranscription {
            return "processing"
        }
        if textInserter.hasPendingRestoration {
            return "restoring-clipboard"
        }
        return nil
    }

    private static var activityFileURL: URL? {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }
        let bundleID = Bundle.main.bundleIdentifier ?? "bartoszbak.org.Super"
        return appSupport
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("active-dictation.json")
    }

    private func syncActivityFile() {
        let phase = currentActivityPhase
        guard phase != activeActivityPhase else { return }
        activeActivityPhase = phase
        guard let url = Self.activityFileURL else { return }
        guard let phase else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let payload = "{\"pid\":\(ProcessInfo.processInfo.processIdentifier),\"phase\":\"\(phase)\",\"updatedAt\":\(Int(Date().timeIntervalSince1970))}\n"
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(payload.utf8).write(to: url, options: .atomic)
        } catch {
            SuperLog.warning("Dictate activity state write failed; error=\(error.localizedDescription)")
        }
    }

    private func clearActivityFile() {
        activeActivityPhase = nil
        guard let url = Self.activityFileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func clearStaleActivityFileIfNeeded() {
        guard let url = activityFileURL,
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pidNumber = json["pid"] as? NSNumber else {
            return
        }
        let pid = pid_t(pidNumber.int32Value)
        if pid <= 0 || pid == ProcessInfo.processInfo.processIdentifier || kill(pid, 0) != 0 {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func discard(_ recording: DictateAudioAccumulator.SealedCapture) {
        Task.detached(priority: .utility) {
            _ = recording
        }
    }

    private static func logDescription(
        configuration: DictateProviderConfiguration,
        metrics: DictateTranscriptionMetrics
    ) -> String {
        let trimmedDuration = metrics.trimmedDuration.map(durationDescription)
            ?? "unavailable"
        let encodedByteCount = metrics.encodedByteCount.map(String.init)
            ?? "unavailable"
        let transcriptCharacterCount = metrics.transcriptCharacterCount.map(String.init)
            ?? "unavailable"
        let insertionMilliseconds = metrics.insertionDuration.map(millisecondsDescription)
            ?? "unavailable"
        let pasteDispatchMilliseconds = metrics.pasteDispatchDuration.map(millisecondsDescription)
            ?? "unavailable"
        let releaseToPasteMilliseconds = metrics.releaseToPasteDuration.map(millisecondsDescription)
            ?? "unavailable"
        let endToEndMilliseconds = metrics.endToEndDuration.map(millisecondsDescription)
            ?? "unavailable"
        let providerRequestRTF = realTimeFactorDescription(
            elapsedDuration: metrics.networkDuration,
            audioDuration: metrics.trimmedDuration
        )
        let preparationRTF = realTimeFactorDescription(
            elapsedDuration: metrics.prepareDuration,
            audioDuration: metrics.originalDuration
        )
        let endToEndRTF = realTimeFactorDescription(
            elapsedDuration: metrics.endToEndDuration,
            audioDuration: metrics.originalDuration
        )
        return "provider=\(configuration.provider.rawValue); model=\(logValue(configuration.modelID)); originalDurationSeconds=\(durationDescription(metrics.originalDuration)); trimmedDurationSeconds=\(trimmedDuration); encodedByteCount=\(encodedByteCount); transcriptCharacterCount=\(transcriptCharacterCount); prepareMilliseconds=\(millisecondsDescription(metrics.prepareDuration)); preparationRTF=\(preparationRTF); networkMilliseconds=\(millisecondsDescription(metrics.networkDuration)); providerRequestRTF=\(providerRequestRTF); processingMilliseconds=\(millisecondsDescription(metrics.processingDuration)); pasteDispatchMilliseconds=\(pasteDispatchMilliseconds); releaseToPasteMilliseconds=\(releaseToPasteMilliseconds); insertionMilliseconds=\(insertionMilliseconds); endToEndMilliseconds=\(endToEndMilliseconds); endToEndRTF=\(endToEndRTF)"
    }

    private static func durationDescription(_ duration: TimeInterval) -> String {
        String(format: "%.3f", duration)
    }

    private static func millisecondsDescription(_ duration: TimeInterval) -> String {
        String(Int((max(0, duration) * 1_000).rounded()))
    }

    private static func realTimeFactorDescription(
        elapsedDuration: TimeInterval?,
        audioDuration: TimeInterval?
    ) -> String {
        guard let elapsedDuration,
              let factor = DictateTranscriptionTiming.realTimeFactor(
                elapsedDuration: elapsedDuration,
                audioDuration: audioDuration
              ) else {
            return "unavailable"
        }
        return String(format: "%.3f", factor)
    }

    private static func logValue(_ value: String) -> String {
        let collapsed = value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.isEmpty ? "none" : String(collapsed.prefix(512))
    }

    private func ensureMicrophoneAccess() async -> Bool {
        let granted: Bool
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            granted = true
        case .notDetermined:
            granted = await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            granted = false
        @unknown default:
            granted = false
        }
        onMicrophoneAuthorizationChanged?(microphoneAuthorizationStatusText)
        if !granted {
            SuperLog.warning("Dictate microphone access is not allowed")
        }
        return granted
    }
}

private nonisolated struct DictateTranscriptionMetrics: Sendable {
    let originalDuration: TimeInterval
    let trimmedDuration: TimeInterval?
    let encodedByteCount: Int?
    let transcriptCharacterCount: Int?
    let prepareDuration: TimeInterval
    let networkDuration: TimeInterval
    let processingStartedAt: TimeInterval
    private(set) var insertionDuration: TimeInterval? = nil
    private(set) var endToEndDuration: TimeInterval? = nil
    private(set) var pasteDispatchDuration: TimeInterval? = nil
    private(set) var releaseToPasteDuration: TimeInterval? = nil

    var processingDuration: TimeInterval {
        prepareDuration + networkDuration
    }

    mutating func notePasteDispatched(at dispatchedAt: TimeInterval, insertionStartedAt: TimeInterval) {
        pasteDispatchDuration = max(0, dispatchedAt - insertionStartedAt)
        releaseToPasteDuration = max(0, dispatchedAt - processingStartedAt)
    }

    mutating func complete(
        at completedAt: TimeInterval,
        insertionStartedAt: TimeInterval? = nil
    ) {
        if let insertionStartedAt {
            insertionDuration = max(0, completedAt - insertionStartedAt)
        }
        endToEndDuration = max(0, completedAt - processingStartedAt)
    }
}

private nonisolated struct DictateOperationFailure: LocalizedError, Sendable {
    let message: String

    init(_ error: Error, redacting secret: String? = nil) {
        var description = error.localizedDescription
        if let secret, !secret.isEmpty {
            description = description.replacingOccurrences(
                of: secret,
                with: "[redacted]"
            )
        }
        let sanitized = description.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) ? " " : String(scalar)
        }.joined()
        let collapsed = sanitized
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        message = collapsed.isEmpty
            ? "Dictation failed."
            : String(collapsed.prefix(500))
    }

    init(message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

nonisolated final class DictateAudioLevelSource: @unchecked Sendable {
    /// Enough mono history for the bottom pill's spectrum FFT at 48 kHz.
    static let recentSampleCapacity = 4_096

    private let lock = NSLock()
    private var storedLevel: Float = 0
    private var hasReceivedAudio = false
    private var isCaptureActive = true
    // Preallocated so the realtime tap never allocates.
    private let recentSamples: UnsafeMutablePointer<Float>
    private var recentWriteIndex = 0
    private var recentSampleCount = 0
    private var storedSampleRate: Double = 0

    init() {
        recentSamples = .allocate(capacity: Self.recentSampleCapacity)
        recentSamples.initialize(repeating: 0, count: Self.recentSampleCapacity)
    }

    deinit {
        recentSamples.deallocate()
    }

    var sample: (level: Float, hasAudio: Bool, isActive: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (storedLevel, hasReceivedAudio, isCaptureActive)
    }

    var sampleRate: Double {
        lock.lock()
        defer { lock.unlock() }
        return storedSampleRate
    }

    /// Copies the newest mono samples into `destination`, oldest first,
    /// zero-padding the front when less history is available.
    func copyRecentSamples(
        into destination: UnsafeMutableBufferPointer<Float>
    ) -> (hasAudio: Bool, isActive: Bool) {
        guard let base = destination.baseAddress else {
            let current = sample
            return (current.hasAudio, current.isActive)
        }
        lock.lock()
        defer { lock.unlock() }
        let capacity = Self.recentSampleCapacity
        let copyCount = min(destination.count, recentSampleCount, capacity)
        let padding = destination.count - copyCount
        if padding > 0 {
            base.update(repeating: 0, count: padding)
        }
        var readIndex = (recentWriteIndex - copyCount + capacity) % capacity
        var written = padding
        while written < destination.count {
            let run = min(destination.count - written, capacity - readIndex)
            (base + written).update(from: recentSamples + readIndex, count: run)
            written += run
            readIndex = (readIndex + run) % capacity
        }
        return (hasReceivedAudio, isCaptureActive)
    }

    func update(from buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData,
              buffer.frameLength > 0 else { return }
        let channelCount = max(1, Int(buffer.format.channelCount))
        let stride = vDSP_Stride(buffer.stride)
        storeRecentSamples(
            channels: channels,
            channelCount: channelCount,
            stride: Int(stride),
            frameCount: Int(buffer.frameLength),
            sampleRate: buffer.format.sampleRate
        )
        var summedSquares: Float = 0
        for channelIndex in 0..<channelCount {
            var channelRMS: Float = 0
            vDSP_rmsqv(
                channels[channelIndex],
                stride,
                &channelRMS,
                vDSP_Length(buffer.frameLength)
            )
            summedSquares += channelRMS * channelRMS
        }
        let rms = sqrt(summedSquares / Float(channelCount))
        let decibels = 20 * log10(max(rms, 0.000_001))
        let normalized = min(1, max(0, (decibels + 60) / 40))
        lock.lock()
        storedLevel = normalized
        hasReceivedAudio = true
        lock.unlock()
    }

    func markCaptureStopped() {
        lock.lock()
        storedLevel = 0
        isCaptureActive = false
        lock.unlock()
    }

    private func storeRecentSamples(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        stride: Int,
        frameCount: Int,
        sampleRate: Double
    ) {
        let capacity = Self.recentSampleCapacity
        // Only the newest `capacity` frames can survive the ring anyway.
        let firstFrame = max(0, frameCount - capacity)
        let channelScale = 1 / Float(channelCount)
        lock.lock()
        defer { lock.unlock() }
        storedSampleRate = sampleRate
        for frame in firstFrame..<frameCount {
            var mono: Float = 0
            for channelIndex in 0..<channelCount {
                mono += channels[channelIndex][frame * stride]
            }
            recentSamples[recentWriteIndex] = mono * channelScale
            recentWriteIndex = (recentWriteIndex + 1) % capacity
        }
        recentSampleCount = min(capacity, recentSampleCount + frameCount - firstFrame)
    }
}

@MainActor
private final class TemporaryMicrophoneCaptureController {

    private static func defaultAudioInputName() -> String? {
        AVCaptureDevice.default(for: .audio)?.localizedName
    }

    private static func availableAudioInputNames() -> [String] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInMicrophone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices.map(\.localizedName)
    }

    struct CaptureSession {
        let levelSource: DictateAudioLevelSource
        let format: AVAudioFormat
    }

    var onCaptureInvalidated: (() -> Void)?
    var onCaptureTerminated: ((DictateAudioCaptureError) -> Void)?

    private var engine: AVAudioEngine?
    private var inputNode: AVAudioInputNode?
    private var levelSource: DictateAudioLevelSource?
    private var accumulator: DictateAudioAccumulator?
    private var configurationObserver: NSObjectProtocol?
    private var hardwareShutdown: Task<Void, Never>?
    private var helperSession: DictateMicrophoneHelper.Session?
    private var hardwareStartup: Task<DictateMicrophoneHardwareCapture, Error>?
    private var startupID: UUID?

    /// Set when the input changed under a running capture. The engine has
    /// stopped by then, but the audio captured so far is still valid and
    /// must count as an active capture so the hold can finish with it.
    private var captureWasInvalidated = false

    var isCapturing: Bool {
        engine?.isRunning == true
            || helperSession != nil
            || (captureWasInvalidated && accumulator != nil)
    }

    /// The tap hook runs on the realtime audio thread and must only touch
    /// the hook itself, never actor state; pass a closure that captures a
    /// Sendable session weakly.
    func start(
        tapHook: ((AVAudioPCMBuffer) -> Void)? = nil,
        targetSampleSink: DictateTargetSampleSink? = nil,
        preparationChunkDuration: TimeInterval? = nil
    ) async throws -> CaptureSession {
        stopAndDiscard()
        let startupID = UUID()
        self.startupID = startupID
        // A rapid new hold waits for the previous engine to finish closing.
        // This wait happens at startup, never before the finished audio transcribes.
        await hardwareShutdown?.value
        try Task.checkCancellation()
        hardwareShutdown = nil

        if DictatePreferences.shared.keepsAirPodsOnOtherDevices,
           DictateMicrophoneHelper.shared.isAvailable {
            do {
                return try await startInHelper(
                    tapHook: tapHook,
                    targetSampleSink: targetSampleSink,
                    preparationChunkDuration: preparationChunkDuration
                )
            } catch DictateMicrophoneHelper.Failure.unavailable(let reason) {
                SuperLog.warning("Dictate microphone helper unavailable; recording in Super instead; reason=\(reason)")
                try Task.checkCancellation()
            }
        }

        // Opening a Bluetooth input can block in Core Audio for seconds.
        // Keep that work off MainActor so release/cancel events run on time.
        let startup = DictateMicrophoneHardwareStartup(
            tapHook: tapHook, targetSampleSink: targetSampleSink,
            preparationChunkDuration: preparationChunkDuration
        )
        let opening = Task.detached(priority: .userInitiated) { [weak self] in
            try startup.run { [weak self] accumulator, error in
                DispatchQueue.main.async { [weak self, weak accumulator] in
                    guard let self, let accumulator, self.accumulator === accumulator else { return }
                    self.onCaptureTerminated?(error)
                }
            }
        }
        hardwareStartup = opening
        let capture: DictateMicrophoneHardwareCapture
        do {
            capture = try await opening.value
        } catch {
            guard self.startupID == startupID, !Task.isCancelled else { throw CancellationError() }
            hardwareStartup = nil
            throw error
        }
        // stopAndDiscard transfers a cancelled startup to the shutdown task.
        guard self.startupID == startupID else { throw CancellationError() }
        hardwareStartup = nil
        if Task.isCancelled {
            hardwareShutdown = Task.detached { capture.stop() }
            throw CancellationError()
        }
        let engine = capture.engine
        let format = capture.format
        self.engine = engine
        inputNode = capture.inputNode
        levelSource = capture.levelSource
        accumulator = capture.accumulator
        let engineID = ObjectIdentifier(engine)
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.engine.map(ObjectIdentifier.init) == engineID else { return }
                SuperLog.warning("Dictate microphone capture was invalidated; previousFormat=\(format)")
                self.captureWasInvalidated = true
                self.onCaptureInvalidated?()
            }
        }
        SuperLog.info("Dictate microphone capture starting; defaultInput=\(Self.defaultAudioInputName() ?? "none"); format=\(format)")
        return CaptureSession(levelSource: capture.levelSource, format: format)
    }

    /// Records in `SuperMicrophone` so starting a recording doesn't take
    /// AirPods from another device. Same contract as the in-process path:
    /// buffers reach the accumulator, level meter and `tapHook` off the main
    /// actor, here on the helper's reader thread.
    private func startInHelper(
        tapHook: ((AVAudioPCMBuffer) -> Void)?,
        targetSampleSink: DictateTargetSampleSink?,
        preparationChunkDuration: TimeInterval?
    ) async throws -> CaptureSession {
        let session = DictateMicrophoneHelper.Session()
        helperSession = session
        let started: DictateMicrophoneHelper.Started
        do {
            started = try await DictateMicrophoneHelper.shared.start(session)
        } catch DictateMicrophoneHelper.Failure.startFailed(let code, let message) {
            SuperLog.warning("Dictate microphone helper could not start; code=\(code); message=\(message)")
            stopAndDiscard()
            switch code {
            case DictateMicrophoneHelper.FailureCode.noInputDevice: throw DictateAudioCaptureError.noInputDevice
            case DictateMicrophoneHelper.FailureCode.unsupportedInputFormat: throw DictateAudioCaptureError.unsupportedInputFormat
            default: throw DictateAudioCaptureError.engineDidNotStart
            }
        } catch {
            if helperSession === session { helperSession = nil }
            session.close()
            throw error
        }
        guard helperSession === session else {
            session.close()
            throw CancellationError()
        }
        guard DictateAudioAccumulator.supportsCaptureSampleRate(started.sampleRate),
              let format = AVAudioFormat(standardFormatWithSampleRate: started.sampleRate, channels: 1) else {
            stopAndDiscard()
            throw DictateAudioCaptureError.unsupportedInputFormat
        }

        let levelSource = DictateAudioLevelSource()
        let accumulator = DictateAudioAccumulator(
            sampleRate: format.sampleRate,
            preparesIncrementally: true,
            targetSampleSink: targetSampleSink,
            preparationChunkDuration: preparationChunkDuration
        )
        SuperLog.info(
            "Dictate microphone capture starting; helper=SuperMicrophone; input=\(started.deviceName); defaultInput=\(Self.defaultAudioInputName() ?? "none"); format=\(format)"
        )
        self.levelSource = levelSource
        self.accumulator = accumulator
        session.attach(
            samples: { [weak self] samples in
                guard !samples.isEmpty,
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                      let channel = buffer.floatChannelData?[0] else { return }
                buffer.frameLength = AVAudioFrameCount(samples.count)
                samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
                if accumulator.append(from: buffer, onAcceptedBuffer: {
                    levelSource.update(from: buffer)
                    tapHook?(buffer)
                }) {
                    let terminalError: DictateAudioCaptureError = accumulator.hasCaptureError
                        ? .captureStorageFailed
                        : .durationLimitReached
                    DispatchQueue.main.async { [weak self, weak accumulator] in
                        MainActor.assumeIsolated {
                            guard let self,
                                  let accumulator,
                                  self.accumulator === accumulator else { return }
                            self.onCaptureTerminated?(terminalError)
                        }
                    }
                }
            },
            invalidated: { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.helperSession === session else { return }
                        SuperLog.warning(
                            "Dictate microphone capture was invalidated; helper=SuperMicrophone; defaultInput=\(Self.defaultAudioInputName() ?? "none"); availableInputs=\(Self.availableAudioInputNames().joined(separator: ", ")); previousFormat=\(format)"
                        )
                        self.onCaptureInvalidated?()
                    }
                }
            }
        )
        return CaptureSession(levelSource: levelSource, format: format)
    }

    /// Native-rate samples captured so far from `start` on, without stopping
    /// capture, plus their sample rate.
    func recentSamples(from start: Int) -> (samples: [Float], sampleRate: Double)? {
        guard let accumulator else { return nil }
        return (accumulator.copyWrittenSamples(from: start), accumulator.sampleRate)
    }

    var captureSampleRate: Double? { accumulator?.sampleRate }

    func stopAndTakeRecording() -> DictateAudioAccumulator.SealedCapture? {
        let recording = accumulator?.seal()
        stopHardwareCapture()
        clearCaptureReferences()
        return recording
    }

    func stopAndDiscard() {
        if let opening = hardwareStartup {
            hardwareStartup = nil
            hardwareShutdown = Task.detached(priority: .userInitiated) {
                if let capture = try? await opening.value { capture.stop() }
            }
        }
        let discardedRecording = accumulator?.seal()
        stopHardwareCapture()
        clearCaptureReferences()
        if let discardedRecording {
            Task.detached(priority: .utility) {
                // Cancellation can race the queued limit callback. A full
                // recording must still survive that path on disk.
                guard discardedRecording.limitReached else { return }
                do {
                    let url = try DictateAudioRecovery.save(discardedRecording)
                    await SuperLog.info("Dictate recording backup saved after cancellation; path=\(url.path)")
                } catch {
                    await SuperLog.error("Dictate recording backup failed after cancellation; error=\(error.localizedDescription)")
                }
            }
        }
    }

    private func stopHardwareCapture() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        levelSource?.markCaptureStopped()
        if let helperSession {
            helperSession.close()
            self.helperSession = nil
            hardwareShutdown = Task.detached(priority: .userInitiated) {
                await DictateMicrophoneHelper.shared.stop()
            }
            return
        }
        guard let engine else { return }
        let shutdown = DictateMicrophoneHardwareShutdown(engine: engine, inputNode: inputNode)
        hardwareShutdown = Task.detached(priority: .userInitiated) {
            shutdown.run()
        }
    }

    private func clearCaptureReferences() {
        startupID = nil
        captureWasInvalidated = false
        configurationObserver = nil
        helperSession = nil
        inputNode = nil
        engine = nil
        levelSource = nil
        accumulator = nil
    }
}

/// Owns hardware while startup runs outside MainActor, including cleanup if
/// the user ends the hold before Core Audio finishes opening the input.
private nonisolated final class DictateMicrophoneHardwareCapture: @unchecked Sendable {
    let engine: AVAudioEngine
    let inputNode: AVAudioInputNode
    let format: AVAudioFormat
    let levelSource: DictateAudioLevelSource
    let accumulator: DictateAudioAccumulator

    init(engine: AVAudioEngine, inputNode: AVAudioInputNode, format: AVAudioFormat,
         levelSource: DictateAudioLevelSource, accumulator: DictateAudioAccumulator) {
        self.engine = engine
        self.inputNode = inputNode
        self.format = format
        self.levelSource = levelSource
        self.accumulator = accumulator
    }

    func stop() { DictateMicrophoneHardwareShutdown(engine: engine, inputNode: inputNode).run() }
}

private nonisolated final class DictateMicrophoneHardwareStartup: @unchecked Sendable {
    private let tapHook: ((AVAudioPCMBuffer) -> Void)?
    private let targetSampleSink: DictateTargetSampleSink?
    private let preparationChunkDuration: TimeInterval?

    init(tapHook: ((AVAudioPCMBuffer) -> Void)?, targetSampleSink: DictateTargetSampleSink?, preparationChunkDuration: TimeInterval?) {
        self.tapHook = tapHook
        self.targetSampleSink = targetSampleSink
        self.preparationChunkDuration = preparationChunkDuration
    }

    func run(onTerminated: @escaping @Sendable (DictateAudioAccumulator, DictateAudioCaptureError) -> Void) throws -> DictateMicrophoneHardwareCapture {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { throw DictateAudioCaptureError.noInputDevice }
        guard format.commonFormat == .pcmFormatFloat32,
              DictateAudioAccumulator.supportsCaptureSampleRate(format.sampleRate) else {
            throw DictateAudioCaptureError.unsupportedInputFormat
        }
        let level = DictateAudioLevelSource()
        let accumulator = DictateAudioAccumulator(
            sampleRate: format.sampleRate, preparesIncrementally: true,
            targetSampleSink: targetSampleSink, preparationChunkDuration: preparationChunkDuration
        )
        let tapHook = tapHook
        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, _ in
            if accumulator.append(from: buffer, onAcceptedBuffer: {
                level.update(from: buffer)
                tapHook?(buffer)
            }) {
                onTerminated(accumulator, accumulator.hasCaptureError ? .captureStorageFailed : .durationLimitReached)
            }
        }
        let capture = DictateMicrophoneHardwareCapture(engine: engine, inputNode: input, format: format, levelSource: level, accumulator: accumulator)
        do {
            engine.prepare()
            try engine.start()
            guard engine.isRunning else { throw DictateAudioCaptureError.engineDidNotStart }
            return capture
        } catch {
            capture.stop()
            throw error
        }
    }
}

/// After sealing, ownership of the old engine moves to this worker. No
/// actor or future recording touches it while hardware shutdown runs.
nonisolated private final class DictateMicrophoneHardwareShutdown: @unchecked Sendable {
    private let engine: AVAudioEngine
    private let inputNode: AVAudioInputNode?

    init(engine: AVAudioEngine, inputNode: AVAudioInputNode?) {
        self.engine = engine
        self.inputNode = inputNode
    }

    func run() {
        inputNode?.removeTap(onBus: 0)
        engine.stop()
        engine.reset()
    }
}

private nonisolated enum DictateAudioCaptureError: LocalizedError {
    case noInputDevice
    case engineDidNotStart
    case unsupportedInputFormat
    case durationLimitReached
    case captureStorageFailed

    var errorDescription: String? {
        switch self {
        case .noInputDevice:
            return "No microphone input is available."
        case .engineDidNotStart:
            return "The microphone engine did not start."
        case .unsupportedInputFormat:
            return "The selected microphone format is not supported by Dictate."
        case .durationLimitReached:
            return "Dictate recordings are limited to ten minutes."
        case .captureStorageFailed:
            return "The microphone recording could not be buffered safely."
        }
    }
}

@MainActor
private final class DictateIndicatorPresenter {
    /// The bottom pill's cancel and confirm circles.
    var onCancel: (() -> Void)?
    var onConfirm: (() -> Void)?

    private var panel: CursorFollowingPanel?
    private var waveformView: (any DictatePillContentView)?
    private let windowGlow = DictateWindowGlow()
    private var activeStyle: DictateIndicatorStyle?
    private var isProcessing = false
    private var isDismissing = false
    private var awaitingPasteVerification = false
    private var generation = 0

    var isPresented: Bool { activeStyle != nil || panel != nil }

    @discardableResult
    func showWaiting(triggerTimestamp: CFTimeInterval) -> Bool {
        let holdCallbackTimestamp = CACurrentMediaTime()
        dismissImmediately()
        let cursor = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) })
                ?? NSScreen.main else { return false }

        generation &+= 1
        // Snapshot the choice for this session so a settings change cannot
        // create a second indicator halfway through a dictation.
        let style = DictatePreferences.shared.indicatorStyle
        activeStyle = style
        let waveformView: any DictatePillContentView
        let contentSize: CGSize
        let configuration: CursorFollowingPanelConfiguration
        switch style {
        case .windowGlow:
            // Capture connects the microphone level as soon as it is ready.
            // No pill window is created for this indicator.
            windowGlow.start(audioLevel: { 0 })
            return true
        case .bottom:
            let pill = DictateBottomPillView()
            pill.onCancel = { [weak self] in self?.onCancel?() }
            pill.onConfirm = { [weak self] in self?.onConfirm?() }
            waveformView = pill
            contentSize = DictateBottomPillView.preferredSize
            // Shared with Snap's status pill.
            configuration = BottomPill.panelConfiguration
        case .followCursor:
            waveformView = DictateWaveformView()
            contentSize = DictateWaveformView.preferredSize
            var followConfiguration = BottomPill.panelConfiguration
            followConfiguration.placement = .followCursor
            followConfiguration.cursorOffset = CGVector(dx: 15, dy: -15)
            followConfiguration.contentMargin = CursorFollowingPanelConfiguration.standard.contentMargin
            configuration = followConfiguration
        }
        let panel = CursorFollowingPanel(
            hostedView: waveformView,
            contentSize: contentSize,
            cursor: cursor,
            screenFrame: screen.frame,
            configuration: configuration
        )
        let presentationStartTimestamp = CACurrentMediaTime()
        waveformView.measureFirstVisibleFrame { frameTimestamp in
            SuperLog.info(
                "Dictate pill appearance measured; "
                    + "eventToHoldCallbackMilliseconds=\(Self.milliseconds(from: triggerTimestamp, to: holdCallbackTimestamp)); "
                    + "pillPreparationMilliseconds=\(Self.milliseconds(from: holdCallbackTimestamp, to: presentationStartTimestamp)); "
                    + "presentationToFirstVisibleFrameMilliseconds=\(Self.milliseconds(from: presentationStartTimestamp, to: frameTimestamp)); "
                    + "eventToFirstVisibleFrameMilliseconds=\(Self.milliseconds(from: triggerTimestamp, to: frameTimestamp))"
            )
        }
        self.panel = panel
        self.waveformView = waveformView
        // Pills for longer work, here and in Snap, make way for this one.
        if style == .bottom { BottomPillSlot.shared.occupy(self) }
        panel.present { [weak self, weak panel] in
            guard let self, let panel, self.panel === panel else { return }
            let fullyVisibleTimestamp = CACurrentMediaTime()
            SuperLog.info(
                "Dictate pill fade-in measured; "
                    + "presentationToFullyVisibleMilliseconds=\(Self.milliseconds(from: presentationStartTimestamp, to: fullyVisibleTimestamp)); "
                    + "eventToFullyVisibleMilliseconds=\(Self.milliseconds(from: triggerTimestamp, to: fullyVisibleTimestamp))"
            )
        }
        return true
    }

    private static func milliseconds(
        from start: CFTimeInterval,
        to end: CFTimeInterval
    ) -> String {
        String(format: "%.1f", (end - start) * 1_000)
    }

    func connect(levelSource: DictateAudioLevelSource) {
        guard isPresented, !isProcessing, !isDismissing else { return }
        if activeStyle == .windowGlow {
            windowGlow.connect {
                let sample = levelSource.sample
                return sample.hasAudio && sample.isActive ? sample.level : 0
            }
        } else {
            waveformView?.start(levelSource: levelSource)
        }
    }

    func bump() {
        guard !isDismissing else { return }
        waveformView?.bump()
    }

    func latchRecording() {
        guard !isProcessing,
              !isDismissing,
              let panel,
              let waveformView else { return }
        waveformView.latchRecording { [weak panel] contentSize in
            panel?.relayout(
                contentSize: contentSize,
                preservingLeadingEdge: true
            )
        }
        // Only the bottom pill has clickable circles; it takes clicks only
        // while they are shown, so the pill never blocks what is under it.
        if waveformView is DictateBottomPillView {
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
        }
    }

    func beginProcessing() {
        guard !isProcessing, isPresented else { return }
        isProcessing = true
        generation &+= 1
        if activeStyle == .windowGlow {
            windowGlow.beginProcessing()
            return
        }
        guard let panel, let waveformView else { return }
        panel.ignoresMouseEvents = true
        waveformView.beginProcessing { [weak panel] contentSize in
            panel?.relayout(
                contentSize: contentSize,
                preservingLeadingEdge: true
            )
        }
    }

    /// How long "Copied" stays readable once the morph has settled.
    private static let copiedHoldDuration = BottomPill.messageHoldDuration

    func pasteDispatched() {
        dismiss(keepingPasteFeedback: true)
    }

    /// Morphs the pill to "Copied", holds it, then fades it out. Pills
    /// without a copied state simply dismiss.
    func showCopied() {
        let restoreFeedback = awaitingPasteVerification
        awaitingPasteVerification = false
        guard (restoreFeedback || !isDismissing),
              let panel,
              let waveformView,
              let morphDuration = waveformView.showCopied() else {
            dismiss()
            return
        }
        if restoreFeedback {
            // A rejected paste may arrive during or after the early fade.
            // Reuse the same pill and placement for its Copied feedback.
            generation &+= 1
            isDismissing = false
            if waveformView is DictateBottomPillView { BottomPillSlot.shared.occupy(self) }
            panel.dismissImmediately()
            panel.present()
        }
        isProcessing = false
        generation &+= 1
        let currentGeneration = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(morphDuration + Self.copiedHoldDuration))
            // A new dictation or dismissal in the meantime takes over.
            guard let self, generation == currentGeneration else { return }
            dismiss()
        }
    }

    func dismiss(keepingPasteFeedback: Bool = false) {
        awaitingPasteVerification = keepingPasteFeedback
        windowGlow.stop()
        activeStyle = nil
        isProcessing = false
        guard !isDismissing else { return }
        guard let panel, let waveformView else { return }
        panel.ignoresMouseEvents = true
        isDismissing = true
        generation &+= 1
        let currentGeneration = generation
        panel.dismiss { [weak self, weak panel, weak waveformView] in
            guard let self,
                  let panel,
                  let waveformView,
                  generation == currentGeneration,
                  self.panel === panel else { return }
            waveformView.stop()
            panel.orderOut(nil)
            BottomPillSlot.shared.vacate(self)
            self.isDismissing = false
            if !self.awaitingPasteVerification {
                self.panel = nil
                self.waveformView = nil
            }
        }
    }

    func dismissImmediately() {
        awaitingPasteVerification = false
        windowGlow.stop(immediately: true)
        activeStyle = nil
        isProcessing = false
        isDismissing = false
        generation &+= 1
        waveformView?.stop()
        panel?.dismissImmediately()
        panel = nil
        waveformView = nil
        BottomPillSlot.shared.vacate(self)
    }
}

@MainActor
private final class DictateWaveformView: NSView, DictatePillContentView {
    static let preferredSize = CGSize(width: 66, height: 29)

    private static let processingSize = CGSize(
        width: preferredSize.height,
        height: preferredSize.height
    )
    private static let latchIndicatorInset: CGFloat = 5
    private static let latchIndicatorDiameter = preferredSize.height
        - latchIndicatorInset * 2
    private static let latchIndicatorPullIn: CGFloat = 6
    private static let latchedSize = CGSize(
        width: preferredSize.width
            + latchIndicatorDiameter
            + latchIndicatorInset
            - latchIndicatorPullIn,
        height: preferredSize.height
    )
    private static let latchTransitionDuration: CFTimeInterval = 0.18
    private static let processingTransitionDuration: CFTimeInterval = 0.18
    private static let waveformFadeDuration: CFTimeInterval = 0.03
    private static let progressIndicatorSize = CGSize(width: 14.5, height: 14.5)
    private static let barCount = 9
    private static let barWidth: CGFloat = 2.25
    private static let barSpacing: CGFloat = 2.5
    private static let waitingDotHeight: CGFloat = 2.8
    private static let minimumBarHeight: CGFloat = 2.8
    private static let maximumBarHeight: CGFloat = 17.25
    private static let darkModeFill = NSColor(
        srgbRed: 16 / 255,
        green: 16 / 255,
        blue: 16 / 255,
        alpha: 1
    )
    private static let lightModeBorderOverlay = NSColor(
        white: 0,
        alpha: 0.10
    )
    private static let darkModeBorderOverlay = NSColor(
        white: 1,
        alpha: 0.10
    )

    private let progressIndicator = NSProgressIndicator(frame: .zero)
    private var displayLink: CADisplayLink?
    private var levelSource: DictateAudioLevelSource?
    private var smoothedLevel: CGFloat = 0
    private var phase: CGFloat = 0
    private var lastTimestamp: CFTimeInterval?
    private var latchTransitionStart: CFTimeInterval?
    private var latchStartSize: CGSize?
    private var latchResizeHandler: ((CGSize) -> Void)?
    private var processingTransitionStart: CFTimeInterval?
    private var processingStartSize: CGSize?
    private var processingStartLatchIndicatorProgress: CGFloat = 0
    private var processingResizeHandler: ((CGSize) -> Void)?
    private var firstVisibleFrameHandler: ((CFTimeInterval) -> Void)?
    private var isLatchTransition = false
    private var isProcessingTransition = false
    private var latchIndicatorProgress: CGFloat = 0
    private var waveformOpacity: CGFloat = 1
    private var barHeights = Array(
        repeating: DictateWaveformView.waitingDotHeight,
        count: DictateWaveformView.barCount
    )

    init() {
        super.init(frame: CGRect(origin: .zero, size: Self.preferredSize))
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        updateChromeForCurrentAppearance()
        progressIndicator.style = .spinning
        progressIndicator.controlSize = .small
        progressIndicator.isIndeterminate = true
        progressIndicator.isDisplayedWhenStopped = false
        progressIndicator.usesThreadedAnimation = true
        progressIndicator.alphaValue = 0
        progressIndicator.frame = Self.progressIndicatorFrame(in: Self.preferredSize)
        addSubview(progressIndicator)
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("Dictating")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChromeForCurrentAppearance()
    }

    func start(levelSource: DictateAudioLevelSource) {
        self.levelSource = levelSource
        ensureDisplayLink()
    }

    func measureFirstVisibleFrame(
        _ handler: @escaping (CFTimeInterval) -> Void
    ) {
        firstVisibleFrameHandler = handler
        ensureDisplayLink()
    }

    func latchRecording(onResize: @escaping (CGSize) -> Void) {
        guard !isLatchTransition,
              !isProcessingTransition,
              bounds.width < Self.latchedSize.width else { return }
        latchTransitionStart = CACurrentMediaTime()
        latchStartSize = bounds.size
        latchResizeHandler = onResize
        isLatchTransition = true
        ensureDisplayLink()
        setAccessibilityLabel("Dictating, recording locked")
    }

    func beginProcessing(onResize: @escaping (CGSize) -> Void) {
        guard !isProcessingTransition else { return }
        levelSource = nil
        isLatchTransition = false
        latchTransitionStart = nil
        latchStartSize = nil
        latchResizeHandler = nil
        processingTransitionStart = CACurrentMediaTime()
        processingStartSize = bounds.size
        processingStartLatchIndicatorProgress = latchIndicatorProgress
        processingResizeHandler = onResize
        isProcessingTransition = true
        waveformOpacity = 1
        ensureDisplayLink()

        progressIndicator.frame = Self.progressIndicatorFrame(in: bounds.size)
        progressIndicator.alphaValue = 0
        progressIndicator.startAnimation(nil)
        setAccessibilityLabel("Processing dictation")
    }

    private func ensureDisplayLink() {
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(displayLinkDidFire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: 60,
            maximum: 120,
            preferred: 120
        )
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        levelSource = nil
        lastTimestamp = nil
        latchTransitionStart = nil
        latchStartSize = nil
        latchResizeHandler = nil
        processingTransitionStart = nil
        processingStartSize = nil
        processingStartLatchIndicatorProgress = 0
        processingResizeHandler = nil
        firstVisibleFrameHandler = nil
        isLatchTransition = false
        isProcessingTransition = false
        latchIndicatorProgress = 0
        waveformOpacity = 1
        smoothedLevel = 0
        progressIndicator.layer?.removeAllAnimations()
        progressIndicator.stopAnimation(nil)
        progressIndicator.alphaValue = 0
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        if let firstVisibleFrameHandler,
           let opacity = layer?.presentation()?.opacity,
           opacity > 0.001 {
            self.firstVisibleFrameHandler = nil
            firstVisibleFrameHandler(link.targetTimestamp)
            if levelSource == nil,
               !isLatchTransition,
               !isProcessingTransition {
                link.invalidate()
                displayLink = nil
                lastTimestamp = nil
                return
            }
        }

        let elapsed = lastTimestamp.map {
            min(1.0 / 30.0, max(1.0 / 240.0, link.timestamp - $0))
        } ?? (1.0 / 120.0)
        lastTimestamp = link.timestamp
        if isLatchTransition {
            updateLatchTransition(at: link.timestamp)
        }
        if isProcessingTransition {
            updateProcessingTransition(at: link.timestamp)
            return
        }
        let sample: (level: Float, hasAudio: Bool, isActive: Bool) = levelSource?.sample
            ?? (level: 0, hasAudio: false, isActive: false)
        guard sample.hasAudio else {
            if barHeights.contains(where: { $0 != Self.waitingDotHeight }) {
                barHeights = Array(
                    repeating: Self.waitingDotHeight,
                    count: Self.barCount
                )
                needsDisplay = true
            }
            return
        }

        let barResponse = CGFloat(1 - exp(-elapsed / 0.10))
        guard sample.isActive else {
            for index in barHeights.indices {
                barHeights[index] += (
                    Self.waitingDotHeight - barHeights[index]
                ) * barResponse
            }
            needsDisplay = true
            return
        }

        phase += CGFloat(elapsed) * 5
        let targetLevel = CGFloat(sample.level)
        let levelTimeConstant = targetLevel > smoothedLevel ? 0.075 : 0.16
        let levelResponse = CGFloat(1 - exp(-elapsed / levelTimeConstant))
        smoothedLevel += (targetLevel - smoothedLevel) * levelResponse

        for index in barHeights.indices {
            let position = CGFloat(index) / CGFloat(Self.barCount - 1)
            let centerEnvelope = 0.45 + sin(position * .pi) * 0.55
            let motion = 0.55 + abs(sin(phase + CGFloat(index) * 0.72)) * 0.45
            let energy = 0.08 + smoothedLevel * 0.92
            let targetHeight = Self.minimumBarHeight
                + (Self.maximumBarHeight - Self.minimumBarHeight)
                    * energy
                    * centerEnvelope
                    * motion
            barHeights[index] += (targetHeight - barHeights[index]) * barResponse
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        currentFillColor.setFill()
        Self.capsulePath(in: bounds).fill()

        NSGraphicsContext.saveGraphicsState()
        let clipBounds = bounds.insetBy(
            dx: CursorPillChrome.outlineWidth,
            dy: CursorPillChrome.outlineWidth
        )
        CursorPillChrome.capsulePath(in: clipBounds).addClip()

        let waveformWidth = CGFloat(Self.barCount) * Self.barWidth
            + CGFloat(Self.barCount - 1) * Self.barSpacing
        let waveformContainerWidth = min(bounds.width, Self.preferredSize.width)
        var x = (waveformContainerWidth - waveformWidth) / 2
        currentWaveformColor.withAlphaComponent(waveformOpacity).setFill()
        for height in barHeights {
            let rect = CGRect(
                x: x,
                y: (bounds.height - height) / 2,
                width: Self.barWidth,
                height: height
            )
            NSBezierPath(
                roundedRect: rect,
                xRadius: Self.barWidth / 2,
                yRadius: Self.barWidth / 2
            ).fill()
            x += Self.barWidth + Self.barSpacing
        }
        NSGraphicsContext.restoreGraphicsState()
        drawLatchIndicator()
        drawBorderOverlay()
    }

    private func drawLatchIndicator() {
        guard latchIndicatorProgress > 0 else { return }
        let diameter = Self.latchIndicatorDiameter
        let center = CGPoint(
            x: bounds.maxX - Self.latchIndicatorInset - diameter / 2,
            y: bounds.midY
        )
        let scale = 0.72 + latchIndicatorProgress * 0.28
        let renderedDiameter = diameter * scale
        let circleRect = CGRect(
            x: center.x - renderedDiameter / 2,
            y: center.y - renderedDiameter / 2,
            width: renderedDiameter,
            height: renderedDiameter
        )
        currentWaveformColor
            .withAlphaComponent(latchIndicatorProgress)
            .setFill()
        NSBezierPath(ovalIn: circleRect).fill()

        let check = NSBezierPath()
        check.move(to: CGPoint(
            x: circleRect.minX + circleRect.width * 0.29,
            y: circleRect.minY + circleRect.height * 0.50
        ))
        check.line(to: CGPoint(
            x: circleRect.minX + circleRect.width * 0.44,
            y: circleRect.minY + circleRect.height * 0.36
        ))
        check.line(to: CGPoint(
            x: circleRect.minX + circleRect.width * 0.71,
            y: circleRect.minY + circleRect.height * 0.65
        ))
        check.lineWidth = 1.75
        check.lineCapStyle = .round
        check.lineJoinStyle = .round
        currentFillColor
            .withAlphaComponent(latchIndicatorProgress)
            .setStroke()
        check.stroke()
    }

    private func drawBorderOverlay() {
        let lineWidth = CursorPillChrome.outlineWidth
        let innerBounds = bounds.insetBy(dx: lineWidth, dy: lineWidth)
        let overlay = Self.capsulePath(in: bounds)
        overlay.append(Self.capsulePath(in: innerBounds))
        overlay.windingRule = .evenOdd
        currentBorderOverlayColor.setFill()
        overlay.fill()
    }

    private static func capsulePath(in bounds: CGRect) -> NSBezierPath {
        CursorPillChrome.capsulePath(in: bounds)
    }

    private func updateLatchTransition(at timestamp: CFTimeInterval) {
        guard let latchTransitionStart,
              let latchStartSize else { return }
        let linearProgress = CGFloat(
            min(
                1,
                max(
                    0,
                    (timestamp - latchTransitionStart)
                        / Self.latchTransitionDuration
                )
            )
        )
        let easedProgress = Self.processingEasedProgress(linearProgress)
        var transitionSize = latchStartSize
        transitionSize.width += (
            Self.latchedSize.width - latchStartSize.width
        ) * easedProgress
        latchResizeHandler?(transitionSize)
        let indicatorLinearProgress = min(
            1,
            max(0, (linearProgress - 0.35) / 0.65)
        )
        latchIndicatorProgress = Self.processingEasedProgress(
            indicatorLinearProgress
        )
        needsDisplay = true
        guard linearProgress >= 1 else { return }
        isLatchTransition = false
        self.latchTransitionStart = nil
        self.latchStartSize = nil
        latchResizeHandler = nil
        latchIndicatorProgress = 1
    }

    private func updateProcessingTransition(at timestamp: CFTimeInterval) {
        guard let processingTransitionStart,
              let processingStartSize else { return }
        let linearProgress = CGFloat(
            min(
                1,
                max(
                    0,
                    (timestamp - processingTransitionStart)
                        / Self.processingTransitionDuration
                )
            )
        )
        let easedProgress = Self.processingEasedProgress(linearProgress)
        let waveformLinearProgress = CGFloat(
            min(
                1,
                max(
                    0,
                    (timestamp - processingTransitionStart) / Self.waveformFadeDuration
                )
            )
        )
        waveformOpacity = 1 - Self.processingEasedProgress(waveformLinearProgress)
        latchIndicatorProgress = processingStartLatchIndicatorProgress
            * waveformOpacity
        var transitionSize = processingStartSize
        transitionSize.width += (
            Self.processingSize.width - processingStartSize.width
        ) * easedProgress
        processingResizeHandler?(transitionSize)
        progressIndicator.frame = Self.progressIndicatorFrame(in: transitionSize)
        progressIndicator.alphaValue = easedProgress
        needsDisplay = true
        guard linearProgress >= 1 else { return }
        isProcessingTransition = false
        self.processingTransitionStart = nil
        self.processingStartSize = nil
        processingStartLatchIndicatorProgress = 0
        processingResizeHandler = nil
        latchIndicatorProgress = 0
        displayLink?.invalidate()
        displayLink = nil
        lastTimestamp = nil
    }

    private static func processingEasedProgress(_ linearProgress: CGFloat) -> CGFloat {
        guard linearProgress > 0 else { return 0 }
        guard linearProgress < 1 else { return 1 }

        // Invert x(t), then evaluate y(t), for cubic-bezier(0, 0, 0.2, 1).
        var lower: CGFloat = 0
        var upper: CGFloat = 1
        for _ in 0..<10 {
            let parameter = (lower + upper) / 2
            let x = 0.6 * parameter * parameter
                + 0.4 * parameter * parameter * parameter
            if x < linearProgress {
                lower = parameter
            } else {
                upper = parameter
            }
        }
        let parameter = (lower + upper) / 2
        return parameter * parameter * (3 - 2 * parameter)
    }

    private static func progressIndicatorFrame(in size: CGSize) -> CGRect {
        CGRect(
            x: (size.width - progressIndicatorSize.width) / 2,
            y: (size.height - progressIndicatorSize.height) / 2,
            width: progressIndicatorSize.width,
            height: progressIndicatorSize.height
        )
    }

    private var usesDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private var currentFillColor: NSColor {
        usesDarkAppearance ? Self.darkModeFill : CursorPillChrome.fill
    }

    private var currentWaveformColor: NSColor {
        usesDarkAppearance ? NSColor.labelColor : CursorPillChrome.labelColor
    }

    private var currentBorderOverlayColor: NSColor {
        usesDarkAppearance
            ? Self.darkModeBorderOverlay
            : Self.lightModeBorderOverlay
    }

    private func updateChromeForCurrentAppearance() {
        needsDisplay = true
    }
}

/// Early transcription and cleanup started when the trigger is released,
/// used only if nothing was said after the release.
nonisolated struct DictateReleaseSpeculation: Sendable {
    let task: Task<String?, Never>
    /// 16 kHz sample the early transcript covers up to.
    let coveredSample: Int
    let startedAt: CFTimeInterval
    /// True when trailing speech is checked against `DictatePreparedAudio`
    /// (whole-clip models like Cohere) rather than chunked blocks.
    let checksPreparedAudio: Bool

    func cancel() {
        task.cancel()
    }
}

/// A thread-safe flag that is set once.
nonisolated final class DictateOnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.withLock { value } }

    func set() { lock.withLock { value = true } }
}
