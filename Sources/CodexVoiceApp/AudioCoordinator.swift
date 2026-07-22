import AVFoundation
import CodexVoiceCore
import Foundation
import Speech

/// Owns the app's sole microphone engine and all Apple speech resources.
///
/// Explicit push-to-talk always interrupts playback. When Apple voice
/// processing is available, an already-running hands-free listener may remain
/// active during engine-owned OpenAI playback for guarded passive barge-in.
@MainActor
public final class AudioCoordinator: NSObject, SpeechProviding {
    public let localeIdentifier: String

    public var contextualStrings: [String]
    public var speechRate: Float = AVSpeechUtteranceDefaultSpeechRate

    public var onPartialTranscript: ((String) -> Void)?
    public var onFinalTranscript: ((String) -> Void)?
    public var onListeningChanged: ((Bool) -> Void)?
    public var onWakePhraseResult: ((WakePhraseMatch?) -> Void)?
    public var onWakeMonitoringChanged: ((Bool) -> Void)?
    public var onSpeakingChanged: ((Bool) -> Void)?
    public var onError: ((SpeechLayerError) -> Void)?
    public var onSpeechOutputEvent: ((SpeechOutputEvent) -> Void)?
    public var onVoiceProcessingStateChanged: ((VoiceProcessingState) -> Void)?

    public private(set) var isListening = false
    public private(set) var isWakeMonitoring = false
    public private(set) var isSpeaking = false

    private enum RecognitionPurpose: Equatable {
        case command
        case wakePhrase
    }

    private let audioEngine: AVAudioEngine
    private let speechRecognizer: SFSpeechRecognizer?
    private let speechSynthesizer: AVSpeechSynthesizer
    private let streamingPlayer: AVAudioPlayerNode
    private let streamingFormat: AVAudioFormat
    private let workingAmbiencePlayer: AVAudioPlayerNode
    private let workingAmbienceMixer: AVAudioMixerNode
    private let workingAmbienceFormat: AVAudioFormat
    private var workingAmbienceBuffer: AVAudioPCMBuffer?

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var recognitionPurpose: RecognitionPurpose?
    private var inputTapInstalled = false
    private var recognitionRequestEnded = false
    private var recognitionGeneration: UInt64 = 0
    private var latestTranscript = ""
    private var silenceEndpointTask: Task<Void, Never>?
    private var finalizationFallbackTask: Task<Void, Never>?
    private var currentUtteranceID: ObjectIdentifier?
    private var speechOutputProvider: SpeechOutputProvider = .apple
    private var openAISpeechTransport: OpenAISpeechTransport?
    private var openAIVoice: OpenAIVoice = .marin
    private var streamingSpeechTask: Task<Void, Never>?
    private var cloudDrainWatchdogTask: Task<Void, Never>?
    private var speechGeneration: UInt64 = 0
    private var pcmAssembler = PCM16LEAssembler()
    private var scheduledPCMBufferCount = 0
    private var cloudStreamFinished = false
    private var cloudStreamFailed = false
    private var cloudAudioStarted = false
    private var passiveBargeInRequested = false
    private var voiceProcessingState: VoiceProcessingState = .disabled
    private var isHandlingEngineConfigurationChange = false
    private var configurationRecoveryTask: Task<Void, Never>?
    private var workingAudioPolicy = WorkingAudioPolicy()
    private var workingAmbienceDelayedStartTask: Task<Void, Never>?
    private var workingAmbienceFadeTask: Task<Void, Never>?
    private var workingAmbienceFadeGeneration: UInt64 = 0
    private var workingAmbienceLoopScheduled = false

    private let silenceEndpointNanoseconds: UInt64 = 1_600_000_000
    private let finalizationFallbackNanoseconds: UInt64 = 1_200_000_000

    public init(
        localeIdentifier: String = "en-US",
        contextualStrings: [String] = [
            "Codex", "Hey Codex", "Hey Code X", "SwiftUI", "Node.js", "App Server"
        ]
    ) {
        self.localeIdentifier = localeIdentifier
        self.contextualStrings = contextualStrings
        self.audioEngine = AVAudioEngine()
        self.speechRecognizer = SFSpeechRecognizer(
            locale: Locale(identifier: localeIdentifier)
        )
        self.speechSynthesizer = AVSpeechSynthesizer()
        self.streamingPlayer = AVAudioPlayerNode()
        self.streamingFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        )!
        self.workingAmbiencePlayer = AVAudioPlayerNode()
        self.workingAmbienceMixer = AVAudioMixerNode()
        self.workingAmbienceFormat = AVAudioFormat(
            standardFormatWithSampleRate: 48_000,
            channels: 2
        )!
        self.workingAmbienceBuffer = nil
        super.init()
        speechSynthesizer.delegate = self
        audioEngine.attach(streamingPlayer)
        audioEngine.connect(
            streamingPlayer,
            to: audioEngine.mainMixerNode,
            format: streamingFormat
        )
        audioEngine.attach(workingAmbiencePlayer)
        audioEngine.attach(workingAmbienceMixer)
        audioEngine.connect(
            workingAmbiencePlayer,
            to: workingAmbienceMixer,
            format: workingAmbienceFormat
        )
        audioEngine.connect(
            workingAmbienceMixer,
            to: audioEngine.mainMixerNode,
            format: workingAmbienceFormat
        )
        workingAmbienceMixer.outputVolume = 0
        workingAmbienceBuffer = Self.makeWorkingAmbienceBuffer(
            format: workingAmbienceFormat
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(audioEngineConfigurationChanged(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: audioEngine
        )
    }

    public var canPreserveRecognitionDuringNaturalSpeech: Bool {
        passiveBargeInRequested
            && voiceProcessingState == .ready
            && speechOutputProvider == .openAI
            && openAISpeechTransport != nil
            && isListening
    }

    public var authorization: SpeechAuthorization {
        SpeechAuthorization(
            microphone: Self.mapMicrophoneAuthorization(
                AVCaptureDevice.authorizationStatus(for: .audio)
            ),
            speechRecognition: Self.mapSpeechAuthorization(
                SFSpeechRecognizer.authorizationStatus()
            )
        )
    }

    public var strictOnDeviceRecognitionAvailable: Bool {
        guard let speechRecognizer else { return false }
        return speechRecognizer.isAvailable && speechRecognizer.supportsOnDeviceRecognition
    }

    public func requestAuthorization() async -> SpeechAuthorization {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        }

        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status)
                }
            }
        }

        return authorization
    }

    public func startPushToTalk() throws {
        try startPushToTalk(enableVoiceProcessing: false)
    }

    public func startPushToTalk(enableVoiceProcessing: Bool) throws {
        // Barge-in is local and immediate; it never waits for recognition.
        stopSpeaking()

        if isListening {
            return
        }

        try startRecognition(
            purpose: .command,
            enableVoiceProcessing: enableVoiceProcessing
        )
    }

    /// Arms local phrase recognition without publishing ambient hypotheses as
    /// command transcripts. Wake and command capture share this same engine,
    /// input tap, and recognition lifecycle; they can never run concurrently.
    public func startWakePhraseMonitoring() throws {
        guard !isSpeaking, !isListening else { return }
        if isWakeMonitoring {
            return
        }

        try startRecognition(
            purpose: .wakePhrase,
            enableVoiceProcessing: false
        )
    }

    private func startRecognition(
        purpose: RecognitionPurpose,
        enableVoiceProcessing: Bool
    ) throws {

        // Invalidate a task that may still be finalizing from the prior press.
        cancelRecognition()

        let currentAuthorization = authorization
        guard currentAuthorization.microphone == .authorized else {
            throw SpeechLayerError.microphonePermissionDenied
        }
        guard currentAuthorization.speechRecognition == .authorized else {
            throw SpeechLayerError.speechRecognitionPermissionDenied
        }
        guard let speechRecognizer, speechRecognizer.isAvailable else {
            throw SpeechLayerError.recognizerUnavailable(
                localeIdentifier: localeIdentifier
            )
        }
        guard speechRecognizer.supportsOnDeviceRecognition else {
            throw SpeechLayerError.onDeviceRecognitionUnavailable(
                localeIdentifier: localeIdentifier
            )
        }

        if enableVoiceProcessing {
            prepareVoiceProcessingIfRequested()
        } else {
            try prepareStandardAudioGraphIfNeeded()
        }

        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw SpeechLayerError.audioInputUnavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        // Dictation is the configuration already proven reliable for this
        // Mac's live command capture. The wake gate remains local and strict;
        // it only changes which transcripts may leave AudioCoordinator.
        request.taskHint = .dictation
        request.contextualStrings = contextualStrings

        recognitionRequest = request
        recognitionPurpose = purpose
        recognitionRequestEnded = false
        latestTranscript = ""
        let sessionGeneration = recognitionGeneration

        recognitionTask = speechRecognizer.recognitionTask(with: request) {
            [weak self] result, error in
            // Move only value data across to the main actor. Speech framework
            // result and error objects are not Sendable.
            let transcript = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errorDescription = error?.localizedDescription

            Task { @MainActor [weak self] in
                self?.handleRecognitionUpdate(
                    transcript: transcript,
                    isFinal: isFinal,
                    errorDescription: errorDescription,
                    generation: sessionGeneration,
                    purpose: purpose
                )
            }
        }

        inputNode.installTap(
            onBus: 0,
            bufferSize: 1_024,
            // The input node cannot perform format conversion. Passing nil
            // uses its post-voice-processing hardware format for this route.
            format: nil
        ) { buffer, _ in
            // Apple's request is designed to receive buffers from this tap.
            // Keep this real-time callback free of conversion and allocation.
            request.append(buffer)
        }
        inputTapInstalled = true

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            cancelRecognition()
            throw SpeechLayerError.audioEngineStartFailed(
                description: error.localizedDescription
            )
        }

        switch purpose {
        case .command:
            setListening(true)
        case .wakePhrase:
            setWakeMonitoring(true)
        }
    }

    public func stopPushToTalk() {
        guard recognitionRequest != nil else { return }
        let sessionGeneration = recognitionGeneration
        stopCaptureAndEndAudio()
        scheduleFinalizationFallback(generation: sessionGeneration)
    }

    public func cancelRecognition() {
        recognitionGeneration &+= 1
        invalidateRecognitionSession(cancelTask: true)
    }

    public func configureSpeechOutput(
        provider: SpeechOutputProvider,
        apiKey: String?,
        voice: OpenAIVoice
    ) {
        if isSpeaking {
            stopSpeaking()
        }
        speechOutputProvider = provider
        openAIVoice = voice
        if let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            openAISpeechTransport = OpenAISpeechTransport(apiKey: apiKey)
        } else {
            openAISpeechTransport = nil
        }
    }

    public func configurePassiveBargeIn(enabled: Bool) {
        passiveBargeInRequested = enabled
        if !enabled {
            updateVoiceProcessingState(.disabled)
        } else if audioEngine.inputNode.isVoiceProcessingEnabled,
                  audioEngine.outputNode.isVoiceProcessingEnabled {
            updateVoiceProcessingState(.ready)
        } else {
            updateVoiceProcessingState(.preparing)
        }
    }

    /// Configures the optional, nonverbal focus bed. The gain is clamped by
    /// `WorkingAudioPolicy`; ambience is disabled until explicitly enabled.
    public func configureWorkingAmbience(enabled: Bool, gain: Double) {
        applyWorkingAudioEvent(.configure(
            enabled: enabled,
            requestedGain: gain
        ))
    }

    /// Starts ambience timing only after App Server has authoritatively
    /// published `turn/started` for this identifier.
    public func workingTurnStarted(id: String) {
        applyWorkingAudioEvent(.turnStarted(id: id))
    }

    /// Stops and unschedules ambience for every authoritative terminal state.
    public func workingTurnCompleted(id: String) {
        applyWorkingAudioEvent(.turnCompleted(id: id))
    }

    public func workingApprovalChanged(_ awaitingApproval: Bool) {
        applyWorkingAudioEvent(.approvalChanged(awaitingApproval))
    }

    /// Local Stop is synchronous for optional output and does not claim that
    /// Codex itself stopped before its terminal event arrives.
    public func workingLocalStop() {
        applyWorkingAudioEvent(.localStop)
    }

    public func workingDisconnected() {
        applyWorkingAudioEvent(.disconnected)
    }

    private func prepareVoiceProcessingIfRequested() {
        guard passiveBargeInRequested else { return }

        // Voice processing may only be enabled while the engine is stopped.
        // If the optional loop is the sole engine owner, invalidate and
        // unschedule it first, then give it a fresh delayed generation after
        // setup. This preserves natural interruption instead of allowing an
        // ambience-only engine run to make voice processing unavailable.
        let suspendedWorkingAmbience = audioEngine.isRunning
            && workingAmbienceLoopScheduled
            && !isListening
            && !isSpeaking
        if suspendedWorkingAmbience {
            applyWorkingAudioEvent(.routeInvalidated)
        }

        guard !audioEngine.isRunning else {
            updateVoiceProcessingState(.unavailable(
                "Voice processing can only be enabled while the audio engine is stopped."
            ))
            return
        }

        let inputNode = audioEngine.inputNode
        _ = audioEngine.outputNode
        do {
            if !inputNode.isVoiceProcessingEnabled {
                try inputNode.setVoiceProcessingEnabled(true)
            }
            inputNode.isVoiceProcessingBypassed = false
            guard inputNode.isVoiceProcessingEnabled,
                  audioEngine.outputNode.isVoiceProcessingEnabled
            else {
                throw SpeechLayerError.audioEngineStartFailed(
                    description: "macOS did not enable voice processing on both audio I/O nodes."
                )
            }
            updateVoiceProcessingState(.ready)
        } catch {
            updateVoiceProcessingState(.unavailable(error.localizedDescription))
        }

        if suspendedWorkingAmbience {
            finishWorkingAudioRouteRecovery()
        }
    }

    /// Wake, push-to-talk, and the first post-wake command use Apple's proven
    /// standard input graph. Voice processing is reserved for correction
    /// capture, where its echo reference is required for natural barge-in.
    /// Leaving the aggregate voice-processing graph enabled after correction
    /// capture can make on-device Speech receive levels but no hypotheses.
    private func prepareStandardAudioGraphIfNeeded() throws {
        let inputNode = audioEngine.inputNode
        guard inputNode.isVoiceProcessingEnabled else {
            updateVoiceProcessingState(
                passiveBargeInRequested ? .preparing : .disabled
            )
            return
        }

        let suspendedWorkingAmbience = audioEngine.isRunning
            && workingAmbienceLoopScheduled
            && !isListening
            && !isSpeaking
        if suspendedWorkingAmbience {
            applyWorkingAudioEvent(.routeInvalidated)
        }

        guard !audioEngine.isRunning else {
            throw SpeechLayerError.audioEngineStartFailed(
                description: "The standard microphone graph could not be restored while audio was active."
            )
        }

        do {
            try inputNode.setVoiceProcessingEnabled(false)
        } catch {
            if suspendedWorkingAmbience {
                finishWorkingAudioRouteRecovery()
            }
            throw SpeechLayerError.audioEngineStartFailed(
                description: "The standard microphone graph could not be restored: \(error.localizedDescription)"
            )
        }

        updateVoiceProcessingState(
            passiveBargeInRequested ? .preparing : .disabled
        )
        if suspendedWorkingAmbience {
            finishWorkingAudioRouteRecovery()
        }
    }

    private func updateVoiceProcessingState(_ state: VoiceProcessingState) {
        guard voiceProcessingState != state else { return }
        voiceProcessingState = state
        applyWorkingAudioEvent(.voiceProcessingChanged(isReady: state == .ready))
        onVoiceProcessingStateChanged?(state)
    }

    public func speak(_ text: String) {
        _ = speak(text, allowingPassiveBargeIn: false)
    }

    /// Returns true only when the existing recognition request was preserved
    /// as a voice-processed barge-in monitor for this utterance.
    @discardableResult
    public func speak(
        _ text: String,
        allowingPassiveBargeIn: Bool
    ) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }

        stopSpeaking()
        // stopSpeaking() reports its transition synchronously. Determine the
        // truth only after app callbacks had a chance to invalidate capture.
        let preservesRecognition = allowingPassiveBargeIn
            && canPreserveRecognitionDuringNaturalSpeech
        if !preservesRecognition {
            cancelRecognition()
        }

        if speechOutputProvider == .openAI, let openAISpeechTransport {
            speakWithOpenAI(
                text,
                transport: openAISpeechTransport,
                generation: speechGeneration
            )
            return preservesRecognition
        }

        if speechOutputProvider == .openAI {
            onSpeechOutputEvent?(.appleFallback(reason: "No OpenAI API key is configured."))
        }
        speakWithApple(text)
        return false
    }

    private func speakWithApple(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: localeIdentifier)
        utterance.rate = speechRate
        currentUtteranceID = ObjectIdentifier(utterance)
        setSpeaking(true)
        speechSynthesizer.speak(utterance)
    }

    public func stopSpeaking() {
        speechGeneration &+= 1
        streamingSpeechTask?.cancel()
        streamingSpeechTask = nil
        streamingPlayer.stop()
        resetStreamingState()

        currentUtteranceID = nil
        if speechSynthesizer.isSpeaking || speechSynthesizer.isPaused {
            _ = speechSynthesizer.stopSpeaking(at: .immediate)
        }
        setSpeaking(false)
        stopEngineIfIdle()
    }

    private func speakWithOpenAI(
        _ text: String,
        transport: OpenAISpeechTransport,
        generation: UInt64
    ) {
        resetStreamingState()
        setSpeaking(true)
        onSpeechOutputEvent?(.openAIRequested)

        let voice = openAIVoice
        streamingSpeechTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                for segment in SpeechTextChunker.chunks(text) {
                    try Task.checkCancellation()
                    let request = OpenAISpeechRequest(input: segment, voice: voice)
                    let stream = try transport.stream(request: request)
                    for try await data in stream {
                        try Task.checkCancellation()
                        try enqueuePCM(data, generation: generation)
                    }
                }
                try finishCloudStream(generation: generation)
            } catch is CancellationError {
                // Local Stop or a replacement utterance already invalidated
                // this generation and updated speaking state synchronously.
            } catch {
                handleCloudFailure(error, text: text, generation: generation)
            }
        }
    }

    private func enqueuePCM(_ data: Data, generation: UInt64) throws {
        guard generation == speechGeneration, !data.isEmpty else { return }
        for audioData in pcmAssembler.append(data) {
            try schedulePCMBuffer(audioData, generation: generation)
        }
    }

    private func schedulePCMBuffer(
        _ audioData: Data,
        generation: UInt64
    ) throws {
        guard generation == speechGeneration, !audioData.isEmpty else { return }
        let frameCount = AVAudioFrameCount(audioData.count / 2)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: streamingFormat,
            frameCapacity: frameCount
        ), let destination = buffer.int16ChannelData?.pointee else {
            throw SpeechLayerError.synthesisFailed(
                description: "The streamed PCM buffer could not be created."
            )
        }

        buffer.frameLength = frameCount
        audioData.withUnsafeBytes { bytes in
            if let source = bytes.baseAddress {
                memcpy(destination, source, audioData.count)
            }
        }

        if !audioEngine.isRunning {
            audioEngine.prepare()
            do {
                try audioEngine.start()
            } catch {
                throw SpeechLayerError.synthesisFailed(
                    description: "The natural-voice audio engine could not start: \(error.localizedDescription)"
                )
            }
        }

        scheduledPCMBufferCount += 1
        cloudAudioStarted = true
        streamingPlayer.scheduleBuffer(
            buffer,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.didPlayPCMBuffer(generation: generation)
            }
        }
        if !streamingPlayer.isPlaying {
            streamingPlayer.play()
        }
    }

    private func finishCloudStream(generation: UInt64) throws {
        guard generation == speechGeneration else { return }
        try flushPendingPCM(generation: generation)
        streamingSpeechTask = nil
        cloudStreamFinished = true
        scheduleCloudDrainWatchdog(generation: generation)
        finishCloudSpeechIfDrained(generation: generation)
    }

    private func flushPendingPCM(generation: UInt64) throws {
        if let finalBuffer = try pcmAssembler.finish() {
            try schedulePCMBuffer(finalBuffer, generation: generation)
        }
    }

    private func didPlayPCMBuffer(generation: UInt64) {
        guard generation == speechGeneration else { return }
        scheduledPCMBufferCount = max(0, scheduledPCMBufferCount - 1)
        finishCloudSpeechIfDrained(generation: generation)
    }

    private func finishCloudSpeechIfDrained(generation: UInt64) {
        guard generation == speechGeneration,
              cloudStreamFinished,
              scheduledPCMBufferCount == 0
        else { return }

        streamingPlayer.stop()
        let completedSuccessfully = !cloudStreamFailed
        resetStreamingState()
        setSpeaking(false)
        stopEngineIfIdle()
        if completedSuccessfully {
            onSpeechOutputEvent?(.openAICompleted)
        }
    }

    private func handleCloudFailure(
        _ error: Error,
        text: String,
        generation: UInt64
    ) {
        guard generation == speechGeneration else { return }
        streamingSpeechTask = nil
        cloudStreamFinished = true
        cloudStreamFailed = true

        if !cloudAudioStarted {
            // AVSpeechSynthesizer renders outside this engine-owned echo
            // reference. Fall back to the proven half-duplex path.
            cancelRecognition()
            streamingPlayer.stop()
            if audioEngine.isRunning && !workingAmbienceLoopScheduled {
                audioEngine.stop()
            }
            resetStreamingState()
            speakWithApple(text)
            onSpeechOutputEvent?(.appleFallback(reason: error.localizedDescription))
            return
        }

        // Network chunks do not align with playback buffers. Once some cloud
        // speech has already played, preserve every complete residual sample
        // instead of clipping the final sub-80 ms tail. An incomplete final
        // sample is discarded safely rather than interpreted as PCM.
        do {
            try flushPendingPCM(generation: generation)
        } catch {
            pcmAssembler.reset()
        }

        // Replaying the full message with Apple after any cloud audio would
        // duplicate speech. Drain what already arrived, report the failure,
        // and let the next turn use the configured provider again.
        onError?(.synthesisFailed(description: error.localizedDescription))
        scheduleCloudDrainWatchdog(generation: generation)
        finishCloudSpeechIfDrained(generation: generation)
    }

    private func scheduleCloudDrainWatchdog(generation: UInt64) {
        cloudDrainWatchdogTask?.cancel()
        guard scheduledPCMBufferCount > 0 else { return }

        // Each normal buffer contains 80 ms. Add two seconds for device and
        // route latency so this is a liveness guard, not ordinary timing.
        let expectedMilliseconds = UInt64(scheduledPCMBufferCount) * 80
        let timeoutNanoseconds = (expectedMilliseconds + 2_000) * 1_000_000
        cloudDrainWatchdogTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
            } catch {
                return
            }
            guard let self,
                  generation == self.speechGeneration,
                  self.cloudStreamFinished,
                  self.scheduledPCMBufferCount > 0
            else { return }

            self.streamingPlayer.stop()
            self.resetStreamingState()
            self.setSpeaking(false)
            self.stopEngineIfIdle()
            self.onError?(.synthesisFailed(
                description: "Natural-voice playback did not finish after the audio stream ended."
            ))
        }
    }

    private func resetStreamingState() {
        cloudDrainWatchdogTask?.cancel()
        cloudDrainWatchdogTask = nil
        pcmAssembler.reset()
        scheduledPCMBufferCount = 0
        cloudStreamFinished = false
        cloudStreamFailed = false
        cloudAudioStarted = false
    }

    @objc nonisolated private func audioEngineConfigurationChanged(
        _ notification: Notification
    ) {
        Task { @MainActor [weak self] in
            self?.scheduleAudioEngineConfigurationRecovery()
        }
    }

    private func scheduleAudioEngineConfigurationRecovery() {
        // Player buffers are not trusted across a hardware graph change.
        // The policy invalidates the delayed-start generation and physically
        // unschedules the loop before the existing speech recovery runs.
        applyWorkingAudioEvent(.routeInvalidated)
        configurationRecoveryTask?.cancel()
        configurationRecoveryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 200_000_000)
            } catch {
                return
            }
            self?.recoverFromAudioEngineConfigurationChange()
        }
    }

    private func recoverFromAudioEngineConfigurationChange() {
        guard !isHandlingEngineConfigurationChange else { return }
        configurationRecoveryTask = nil

        // Local graph setup can also publish a configuration notification.
        // If active audio is still running, there is nothing to rebuild. Idle
        // notifications likewise have no session owner to recover.
        guard isListening || isWakeMonitoring || isSpeaking else {
            if passiveBargeInRequested {
                updateVoiceProcessingState(.preparing)
            }
            finishWorkingAudioRouteRecovery()
            return
        }
        guard !audioEngine.isRunning else {
            finishWorkingAudioRouteRecovery()
            return
        }

        isHandlingEngineConfigurationChange = true

        // A hardware format change already stopped and uninitialized the
        // engine. Abandon partial output and capture; never replay speech that
        // may already have been heard. The conversation adapter will rearm a
        // fresh listener through its existing epoch-checked path.
        stopSpeaking()
        cancelRecognition()
        if passiveBargeInRequested {
            updateVoiceProcessingState(.preparing)
        }

        isHandlingEngineConfigurationChange = false
        finishWorkingAudioRouteRecovery()
        onError?(.audioConfigurationChanged)
    }

    private func finishWorkingAudioRouteRecovery() {
        applyWorkingAudioEvent(.routeRecovered)
        applyWorkingAudioEvent(.voiceProcessingChanged(
            isReady: voiceProcessingState == .ready
        ))
    }

    private func handleRecognitionUpdate(
        transcript: String?,
        isFinal: Bool,
        errorDescription: String?,
        generation: UInt64,
        purpose: RecognitionPurpose
    ) {
        guard generation == recognitionGeneration else { return }

        let transcript = transcript?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let transcript, !transcript.isEmpty {
            latestTranscript = transcript
            if purpose == .command {
                applyWorkingAudioEvent(.humanSpeechChanged(true))
            }
        }

        if isFinal {
            let finalTranscript = Self.nonEmpty(transcript) ?? Self.nonEmpty(latestTranscript)
            // Tear down before invoking app code so a callback may safely start
            // the next session without this completion invalidating it.
            recognitionGeneration &+= 1
            invalidateRecognitionSession(cancelTask: false)
            if purpose == .wakePhrase {
                onWakePhraseResult?(finalTranscript.flatMap(WakePhraseMatcher.match))
            } else if let finalTranscript {
                onFinalTranscript?(finalTranscript)
            } else {
                onError?(.noSpeechDetected)
            }
            return
        }

        if let errorDescription {
            let finalTranscript = purpose == .wakePhrase || recognitionRequestEnded
                ? Self.nonEmpty(latestTranscript)
                : nil
            recognitionGeneration &+= 1
            invalidateRecognitionSession(cancelTask: false)
            if purpose == .wakePhrase, let finalTranscript {
                onWakePhraseResult?(WakePhraseMatcher.match(finalTranscript))
            } else if purpose == .wakePhrase {
                onError?(.recognitionFailed(description: errorDescription))
            } else if let finalTranscript {
                onFinalTranscript?(finalTranscript)
            } else {
                onError?(.recognitionFailed(description: errorDescription))
            }
            return
        }

        if let transcript, !transcript.isEmpty {
            if purpose == .command {
                onPartialTranscript?(transcript)
            }
            scheduleSilenceEndpoint(generation: generation)
        }
    }

    private func stopCaptureAndEndAudio() {
        if inputTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            inputTapInstalled = false
        }
        if !recognitionRequestEnded {
            recognitionRequest?.endAudio()
            recognitionRequestEnded = true
        }
        switch recognitionPurpose {
        case .command:
            setListening(false)
        case .wakePhrase:
            setWakeMonitoring(false)
        case nil:
            break
        }
        stopEngineIfIdle()
    }

    private func stopEngineIfIdle() {
        guard audioEngine.isRunning,
              !isListening,
              !isWakeMonitoring,
              !isSpeaking,
              !workingAmbienceLoopScheduled
        else { return }
        audioEngine.stop()
    }

    private func invalidateRecognitionSession(cancelTask: Bool) {
        silenceEndpointTask?.cancel()
        finalizationFallbackTask?.cancel()
        silenceEndpointTask = nil
        finalizationFallbackTask = nil
        stopCaptureAndEndAudio()
        if cancelTask {
            recognitionTask?.cancel()
        }
        recognitionTask = nil
        recognitionRequest = nil
        recognitionPurpose = nil
        recognitionRequestEnded = false
        latestTranscript = ""
        applyWorkingAudioEvent(.humanSpeechChanged(false))
    }

    private func scheduleSilenceEndpoint(generation: UInt64) {
        silenceEndpointTask?.cancel()
        silenceEndpointTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: silenceEndpointNanoseconds)
            } catch {
                return
            }
            guard generation == recognitionGeneration,
                  (isListening || isWakeMonitoring),
                  !latestTranscript.isEmpty
            else { return }
            stopPushToTalk()
        }
    }

    private func scheduleFinalizationFallback(generation: UInt64) {
        finalizationFallbackTask?.cancel()
        finalizationFallbackTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: finalizationFallbackNanoseconds)
            } catch {
                return
            }
            guard generation == recognitionGeneration,
                  recognitionRequest != nil
            else { return }

            let finalTranscript = Self.nonEmpty(latestTranscript)
            let purpose = recognitionPurpose
            recognitionGeneration &+= 1
            invalidateRecognitionSession(cancelTask: true)
            if purpose == .wakePhrase {
                onWakePhraseResult?(finalTranscript.flatMap(WakePhraseMatcher.match))
            } else if let finalTranscript {
                onFinalTranscript?(finalTranscript)
            } else {
                onError?(.noSpeechDetected)
            }
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func setListening(_ listening: Bool) {
        guard isListening != listening else { return }
        isListening = listening
        applyWorkingAudioEvent(.listeningChanged(listening))
        onListeningChanged?(listening)
    }

    private func setWakeMonitoring(_ monitoring: Bool) {
        guard isWakeMonitoring != monitoring else { return }
        isWakeMonitoring = monitoring
        onWakeMonitoringChanged?(monitoring)
    }

    private func setSpeaking(_ speaking: Bool) {
        guard isSpeaking != speaking else { return }
        isSpeaking = speaking
        applyWorkingAudioEvent(.speakingChanged(speaking))
        onSpeakingChanged?(speaking)
    }

    private func finishSpeaking(utteranceID: ObjectIdentifier) {
        guard currentUtteranceID == utteranceID else { return }
        currentUtteranceID = nil
        setSpeaking(false)
    }

    private func applyWorkingAudioEvent(_ event: WorkingAudioPolicyEvent) {
        switch event {
        case let .configure(enabled, _):
            if !enabled {
                workingAmbienceDelayedStartTask?.cancel()
                workingAmbienceDelayedStartTask = nil
            }

        case let .turnCompleted(id):
            if workingAudioPolicy.state.activeTurnID == id {
                workingAmbienceDelayedStartTask?.cancel()
                workingAmbienceDelayedStartTask = nil
            }

        case .localStop, .disconnected, .routeInvalidated:
            workingAmbienceDelayedStartTask?.cancel()
            workingAmbienceDelayedStartTask = nil

        default:
            break
        }

        for effect in workingAudioPolicy.reduce(event) {
            performWorkingAudioEffect(effect)
        }
    }

    private func performWorkingAudioEffect(_ effect: WorkingAudioPolicyEffect) {
        switch effect {
        case let .scheduleDelayedStart(turnID, generation, delayMilliseconds):
            scheduleWorkingAmbienceStart(
                turnID: turnID,
                generation: generation,
                delayMilliseconds: delayMilliseconds
            )

        case let .startLoop(gain, fadeMilliseconds):
            startWorkingAmbienceLoop(
                gain: gain,
                fadeMilliseconds: fadeMilliseconds
            )

        case let .fadeTo(gain, durationMilliseconds):
            fadeWorkingAmbience(
                to: gain,
                durationMilliseconds: durationMilliseconds
            )

        case .stopAndUnschedule:
            stopAndUnscheduleWorkingAmbience()
        }
    }

    private func scheduleWorkingAmbienceStart(
        turnID: String,
        generation: UInt64,
        delayMilliseconds: UInt64
    ) {
        workingAmbienceDelayedStartTask?.cancel()
        workingAmbienceDelayedStartTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(
                    nanoseconds: delayMilliseconds * 1_000_000
                )
            } catch {
                return
            }
            guard let self else { return }
            self.applyWorkingAudioEvent(.delayedStartElapsed(
                turnID: turnID,
                generation: generation
            ))
        }
    }

    private func startWorkingAmbienceLoop(
        gain: Double,
        fadeMilliseconds: UInt64
    ) {
        guard let workingAmbienceBuffer else {
            applyWorkingAudioEvent(.routeInvalidated)
            return
        }

        if !workingAmbienceLoopScheduled {
            workingAmbienceMixer.outputVolume = 0
            workingAmbiencePlayer.scheduleBuffer(
                workingAmbienceBuffer,
                at: nil,
                options: .loops
            )
            workingAmbienceLoopScheduled = true
        }

        if !audioEngine.isRunning {
            audioEngine.prepare()
            do {
                try audioEngine.start()
            } catch {
                applyWorkingAudioEvent(.routeInvalidated)
                return
            }
        }

        if !workingAmbiencePlayer.isPlaying {
            workingAmbiencePlayer.play()
        }
        fadeWorkingAmbience(
            to: gain,
            durationMilliseconds: fadeMilliseconds
        )
    }

    private func fadeWorkingAmbience(
        to requestedGain: Double,
        durationMilliseconds: UInt64
    ) {
        guard workingAmbienceLoopScheduled else { return }

        let target = Float(WorkingAudioPolicy.clampedGain(requestedGain))
        let start = workingAmbienceMixer.outputVolume
        workingAmbienceFadeGeneration &+= 1
        let generation = workingAmbienceFadeGeneration
        workingAmbienceFadeTask?.cancel()

        guard durationMilliseconds > 0, start != target else {
            workingAmbienceMixer.outputVolume = target
            workingAmbienceFadeTask = nil
            return
        }

        let stepCount = max(1, Int(durationMilliseconds / 16))
        let stepNanoseconds = max(
            1,
            durationMilliseconds * 1_000_000 / UInt64(stepCount)
        )
        workingAmbienceFadeTask = Task { @MainActor [weak self] in
            for step in 1...stepCount {
                do {
                    try await Task.sleep(nanoseconds: stepNanoseconds)
                } catch {
                    return
                }
                guard let self,
                      self.workingAmbienceFadeGeneration == generation,
                      self.workingAmbienceLoopScheduled
                else { return }

                let linearProgress = Float(step) / Float(stepCount)
                let easedProgress = linearProgress * linearProgress
                    * (3 - 2 * linearProgress)
                self.workingAmbienceMixer.outputVolume = start
                    + ((target - start) * easedProgress)
            }
        }
    }

    private func stopAndUnscheduleWorkingAmbience() {
        workingAmbienceDelayedStartTask?.cancel()
        workingAmbienceDelayedStartTask = nil
        workingAmbienceFadeTask?.cancel()
        workingAmbienceFadeTask = nil
        workingAmbienceFadeGeneration &+= 1
        workingAmbienceMixer.outputVolume = 0
        workingAmbiencePlayer.stop()
        workingAmbienceLoopScheduled = false
        stopEngineIfIdle()
    }

    /// Produces a quiet, deterministic pad and air texture. Every oscillator
    /// completes an integer number of cycles in the buffer, so `.loops` has no
    /// discontinuity. The sound is generated locally and contains no asset or
    /// licensed recording.
    private static func makeWorkingAmbienceBuffer(
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let durationSeconds = 12
        let frameCount = AVAudioFrameCount(
            Int(format.sampleRate) * durationSeconds
        )
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: frameCount
        ), let channels = buffer.floatChannelData else {
            return nil
        }

        buffer.frameLength = frameCount
        let count = Int(frameCount)
        let fullTurn = Double.pi * 2
        let airCycles = [5_040, 6_108, 7_572, 8_976, 10_488, 11_772]
        let airPhases = [0.17, 1.31, 2.43, 3.19, 4.37, 5.11]

        for frame in 0..<count {
            let position = Double(frame) / Double(count)
            let angle = fullTurn * position
            let breath = 0.78
                + (0.14 * sin(angle))
                + (0.05 * sin((angle * 2) + 0.8))
            let pad = (0.13 * sin(angle * 660))
                + (0.075 * sin((angle * 990) + 0.31))
                + (0.045 * sin((angle * 1_320) + 1.07))
                + (0.022 * sin((angle * 1_980) + 2.21))

            var leftAir = 0.0
            var rightAir = 0.0
            for index in airCycles.indices {
                let amplitude = 0.0035 / Double(index + 1).squareRoot()
                let cycle = Double(airCycles[index])
                let phase = airPhases[index]
                leftAir += amplitude * sin((angle * cycle) + phase)
                rightAir += amplitude * sin((angle * cycle) - phase)
            }

            let stereoDrift = 0.012 * sin((angle * 220) + (0.08 * sin(angle)))
            channels[0][frame] = Float((pad * breath) + leftAir + stereoDrift)
            channels[1][frame] = Float((pad * breath) + rightAir - stereoDrift)
        }

        return buffer
    }

    private static func mapMicrophoneAuthorization(
        _ status: AVAuthorizationStatus
    ) -> SpeechAccessStatus {
        switch status {
        case .notDetermined:
            return .notDetermined
        case .authorized:
            return .authorized
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .restricted
        }
    }

    private static func mapSpeechAuthorization(
        _ status: SFSpeechRecognizerAuthorizationStatus
    ) -> SpeechAccessStatus {
        switch status {
        case .notDetermined:
            return .notDetermined
        case .authorized:
            return .authorized
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .restricted
        }
    }
}

extension AudioCoordinator: AVSpeechSynthesizerDelegate {
    public nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        let utteranceID = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.finishSpeaking(utteranceID: utteranceID)
        }
    }

    public nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        let utteranceID = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.finishSpeaking(utteranceID: utteranceID)
        }
    }
}
