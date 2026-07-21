import AVFoundation
import CodexVoiceCore
import Foundation
import Speech

/// Owns the app's sole microphone engine and all Apple speech resources.
///
/// The implementation is deliberately half-duplex: starting push-to-talk
/// immediately stops TTS, while speaking cancels any active recognition.
@MainActor
public final class AudioCoordinator: NSObject, SpeechProviding {
    public let localeIdentifier: String

    public var contextualStrings: [String]
    public var speechRate: Float = AVSpeechUtteranceDefaultSpeechRate

    public var onPartialTranscript: ((String) -> Void)?
    public var onFinalTranscript: ((String) -> Void)?
    public var onListeningChanged: ((Bool) -> Void)?
    public var onSpeakingChanged: ((Bool) -> Void)?
    public var onError: ((SpeechLayerError) -> Void)?
    public var onSpeechOutputEvent: ((SpeechOutputEvent) -> Void)?

    public private(set) var isListening = false
    public private(set) var isSpeaking = false

    private let audioEngine: AVAudioEngine
    private let speechRecognizer: SFSpeechRecognizer?
    private let speechSynthesizer: AVSpeechSynthesizer
    private let streamingPlayer: AVAudioPlayerNode
    private let streamingFormat: AVAudioFormat

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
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

    private let silenceEndpointNanoseconds: UInt64 = 1_600_000_000
    private let finalizationFallbackNanoseconds: UInt64 = 1_200_000_000

    public init(
        localeIdentifier: String = "en-US",
        contextualStrings: [String] = ["Codex", "SwiftUI", "Node.js", "App Server"]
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
        super.init()
        speechSynthesizer.delegate = self
        audioEngine.attach(streamingPlayer)
        audioEngine.connect(
            streamingPlayer,
            to: audioEngine.mainMixerNode,
            format: streamingFormat
        )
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
        // Barge-in is local and immediate; it never waits for recognition.
        stopSpeaking()

        if isListening {
            return
        }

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

        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw SpeechLayerError.audioInputUnavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.taskHint = .dictation
        request.contextualStrings = contextualStrings

        recognitionRequest = request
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
                    generation: sessionGeneration
                )
            }
        }

        inputNode.installTap(
            onBus: 0,
            bufferSize: 1_024,
            format: inputFormat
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

        setListening(true)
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

    public func speak(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        cancelRecognition()
        stopSpeaking()

        if speechOutputProvider == .openAI, let openAISpeechTransport {
            speakWithOpenAI(
                text,
                transport: openAISpeechTransport,
                generation: speechGeneration
            )
            return
        }

        if speechOutputProvider == .openAI {
            onSpeechOutputEvent?(.appleFallback(reason: "No OpenAI API key is configured."))
        }
        speakWithApple(text)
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
        if audioEngine.isRunning, !isListening {
            audioEngine.stop()
        }

        currentUtteranceID = nil
        if speechSynthesizer.isSpeaking || speechSynthesizer.isPaused {
            _ = speechSynthesizer.stopSpeaking(at: .immediate)
        }
        setSpeaking(false)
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
        if audioEngine.isRunning, !isListening {
            audioEngine.stop()
        }
        let completedSuccessfully = !cloudStreamFailed
        resetStreamingState()
        setSpeaking(false)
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
            streamingPlayer.stop()
            if audioEngine.isRunning, !isListening {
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
            if self.audioEngine.isRunning, !self.isListening {
                self.audioEngine.stop()
            }
            self.resetStreamingState()
            self.setSpeaking(false)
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

    private func handleRecognitionUpdate(
        transcript: String?,
        isFinal: Bool,
        errorDescription: String?,
        generation: UInt64
    ) {
        guard generation == recognitionGeneration else { return }

        let transcript = transcript?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let transcript, !transcript.isEmpty {
            latestTranscript = transcript
        }

        if isFinal {
            let finalTranscript = Self.nonEmpty(transcript) ?? Self.nonEmpty(latestTranscript)
            // Tear down before invoking app code so a callback may safely start
            // the next session without this completion invalidating it.
            recognitionGeneration &+= 1
            invalidateRecognitionSession(cancelTask: false)
            if let finalTranscript {
                onFinalTranscript?(finalTranscript)
            } else {
                onError?(.noSpeechDetected)
            }
            return
        }

        if let errorDescription {
            let finalTranscript = recognitionRequestEnded
                ? Self.nonEmpty(latestTranscript)
                : nil
            recognitionGeneration &+= 1
            invalidateRecognitionSession(cancelTask: false)
            if let finalTranscript {
                onFinalTranscript?(finalTranscript)
            } else {
                onError?(.recognitionFailed(description: errorDescription))
            }
            return
        }

        if let transcript, !transcript.isEmpty {
            onPartialTranscript?(transcript)
            scheduleSilenceEndpoint(generation: generation)
        }
    }

    private func stopCaptureAndEndAudio() {
        if inputTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            inputTapInstalled = false
        }
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        if !recognitionRequestEnded {
            recognitionRequest?.endAudio()
            recognitionRequestEnded = true
        }
        setListening(false)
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
        recognitionRequestEnded = false
        latestTranscript = ""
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
                  isListening,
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
            recognitionGeneration &+= 1
            invalidateRecognitionSession(cancelTask: true)
            if let finalTranscript {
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
        onListeningChanged?(listening)
    }

    private func setSpeaking(_ speaking: Bool) {
        guard isSpeaking != speaking else { return }
        isSpeaking = speaking
        onSpeakingChanged?(speaking)
    }

    private func finishSpeaking(utteranceID: ObjectIdentifier) {
        guard currentUtteranceID == utteranceID else { return }
        currentUtteranceID = nil
        setSpeaking(false)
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
