import Foundation

/// A framework-neutral representation of an authorization decision.
public enum SpeechAccessStatus: Sendable, Equatable {
    case notDetermined
    case authorized
    case denied
    case restricted
}

/// The two independent permissions required by Apple's live speech APIs.
public struct SpeechAuthorization: Sendable, Equatable {
    public let microphone: SpeechAccessStatus
    public let speechRecognition: SpeechAccessStatus

    public init(
        microphone: SpeechAccessStatus,
        speechRecognition: SpeechAccessStatus
    ) {
        self.microphone = microphone
        self.speechRecognition = speechRecognition
    }

    public var isAuthorized: Bool {
        microphone == .authorized && speechRecognition == .authorized
    }
}

public enum SpeechLayerError: LocalizedError, Sendable, Equatable {
    case microphonePermissionDenied
    case speechRecognitionPermissionDenied
    case recognizerUnavailable(localeIdentifier: String)
    case onDeviceRecognitionUnavailable(localeIdentifier: String)
    case audioInputUnavailable
    case audioEngineStartFailed(description: String)
    case audioConfigurationChanged
    case recognitionFailed(description: String)
    case synthesisFailed(description: String)
    case noSpeechDetected

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone access is required for push-to-talk."
        case .speechRecognitionPermissionDenied:
            return "Speech Recognition access is required to transcribe push-to-talk audio."
        case let .recognizerUnavailable(localeIdentifier):
            return "Speech recognition is currently unavailable for \(localeIdentifier)."
        case let .onDeviceRecognitionUnavailable(localeIdentifier):
            return "On-device speech recognition is unavailable for \(localeIdentifier)."
        case .audioInputUnavailable:
            return "No usable microphone input format is available."
        case let .audioEngineStartFailed(description):
            return "The microphone audio engine could not start: \(description)"
        case .audioConfigurationChanged:
            return "The audio input or output device changed. Voice capture is restarting."
        case let .recognitionFailed(description):
            return "Speech recognition failed: \(description)"
        case let .synthesisFailed(description):
            return "Speech output failed: \(description)"
        case .noSpeechDetected:
            return "No speech was detected."
        }
    }
}

public enum SpeechOutputEvent: Sendable, Equatable {
    case openAIRequested
    case openAICompleted
    case appleFallback(reason: String)
}

public enum VoiceProcessingState: Sendable, Equatable {
    case disabled
    case preparing
    case ready
    case unavailable(String)
}

/// The app-facing surface for speech capture and output.
///
/// All callbacks are delivered on the main actor. A push-to-talk start cancels
/// current synthesized speech. Passive barge-in is available only when Apple
/// voice processing is active and streamed output traverses the same engine.
@MainActor
public protocol SpeechProviding: AnyObject {
    var isListening: Bool { get }
    var isSpeaking: Bool { get }
    var contextualStrings: [String] { get set }

    var onPartialTranscript: ((String) -> Void)? { get set }
    var onFinalTranscript: ((String) -> Void)? { get set }
    var onListeningChanged: ((Bool) -> Void)? { get set }
    var onSpeakingChanged: ((Bool) -> Void)? { get set }
    var onError: ((SpeechLayerError) -> Void)? { get set }
    var onSpeechOutputEvent: ((SpeechOutputEvent) -> Void)? { get set }
    var onVoiceProcessingStateChanged: ((VoiceProcessingState) -> Void)? { get set }

    var authorization: SpeechAuthorization { get }
    var strictOnDeviceRecognitionAvailable: Bool { get }

    /// Requests only permissions that are still undetermined.
    func requestAuthorization() async -> SpeechAuthorization

    /// Starts a fresh on-device recognition request and task.
    func startPushToTalk() throws

    /// Ends audio input and allows the current recognition task to finalize.
    func stopPushToTalk()

    /// Cancels capture and invalidates callbacks from the current recognition task.
    func cancelRecognition()

    func speak(_ text: String)
    func stopSpeaking()
}
