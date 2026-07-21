import Foundation

/// Logical playback state for the optional, nonverbal working ambience.
///
/// The reducer never owns an audio engine or assumes that an emitted effect
/// succeeded. The adapter must stop ambience on playback errors and may feed a
/// route invalidation back into the reducer.
public enum WorkingAudioPlaybackState: Equatable, Sendable {
    case stopped
    case playing(gain: Double)
    /// The loop remains scheduled at zero gain so a transient blocker can
    /// restore it without restarting at a discontinuous position.
    case ducked
}

public struct WorkingAudioPolicyState: Equatable, Sendable {
    public fileprivate(set) var isEnabled: Bool
    public fileprivate(set) var configuredGain: Double
    public fileprivate(set) var activeTurnID: String?
    public fileprivate(set) var generation: UInt64
    public fileprivate(set) var startDelayElapsed: Bool
    public fileprivate(set) var playbackState: WorkingAudioPlaybackState

    public fileprivate(set) var isConnected: Bool
    public fileprivate(set) var isRouteAvailable: Bool
    public fileprivate(set) var isSpeaking: Bool
    public fileprivate(set) var isListening: Bool
    public fileprivate(set) var hasHumanSpeech: Bool
    public fileprivate(set) var isAwaitingApproval: Bool
    public fileprivate(set) var isVoiceProcessingReady: Bool
    public fileprivate(set) var wasLocallyStopped: Bool

    public init(
        isEnabled: Bool = false,
        configuredGain: Double = WorkingAudioPolicy.defaultGain,
        activeTurnID: String? = nil,
        generation: UInt64 = 0,
        startDelayElapsed: Bool = false,
        playbackState: WorkingAudioPlaybackState = .stopped,
        isConnected: Bool = false,
        isRouteAvailable: Bool = true,
        isSpeaking: Bool = false,
        isListening: Bool = false,
        hasHumanSpeech: Bool = false,
        isAwaitingApproval: Bool = false,
        isVoiceProcessingReady: Bool = false,
        wasLocallyStopped: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.configuredGain = WorkingAudioPolicy.clampedGain(configuredGain)
        self.activeTurnID = activeTurnID
        self.generation = generation
        self.startDelayElapsed = startDelayElapsed
        self.playbackState = playbackState
        self.isConnected = isConnected
        self.isRouteAvailable = isRouteAvailable
        self.isSpeaking = isSpeaking
        self.isListening = isListening
        self.hasHumanSpeech = hasHumanSpeech
        self.isAwaitingApproval = isAwaitingApproval
        self.isVoiceProcessingReady = isVoiceProcessingReady
        self.wasLocallyStopped = wasLocallyStopped
    }
}

public enum WorkingAudioPolicyEvent: Equatable, Sendable {
    case configure(enabled: Bool, requestedGain: Double)
    /// This must be sourced from the App Server `turn/started` event, not from
    /// a locally optimistic "sending" state.
    case turnStarted(id: String)
    case delayedStartElapsed(turnID: String, generation: UInt64)

    case speakingChanged(Bool)
    case listeningChanged(Bool)
    /// A partial transcript or equivalent local VAD confidence should set this
    /// before the utterance is committed.
    case humanSpeechChanged(Bool)
    case approvalChanged(Bool)
    case voiceProcessingChanged(isReady: Bool)

    /// Stops all optional output synchronously while the matching Codex turn
    /// proceeds through its authoritative interruption lifecycle.
    case localStop
    /// Covers every authoritative terminal status: completed, interrupted, or
    /// failed. Stale terminal events cannot stop a newer turn.
    case turnCompleted(id: String)
    case disconnected

    /// Hardware format changes invalidate scheduled player buffers. Recovery
    /// deliberately receives a new delayed-start generation.
    case routeInvalidated
    case routeRecovered
}

public enum WorkingAudioPolicyEffect: Equatable, Sendable {
    case scheduleDelayedStart(
        turnID: String,
        generation: UInt64,
        delayMilliseconds: UInt64
    )
    case startLoop(gain: Double, fadeMilliseconds: UInt64)
    case fadeTo(gain: Double, durationMilliseconds: UInt64)
    case stopAndUnschedule
}

/// Deterministic safety policy for optional working ambience.
///
/// Stable Codex execution state and physical audio state remain separate. A
/// turn can continue while this policy is ducked or stopped, and ambience is
/// never evidence that a tool, command, or turn succeeded.
public struct WorkingAudioPolicy: Sendable {
    public static let defaultGain = 0.05
    public static let maximumGain = 0.12
    public static let startDelayMilliseconds: UInt64 = 900
    public static let fadeInMilliseconds: UInt64 = 180
    public static let duckMilliseconds: UInt64 = 90
    public static let restoreMilliseconds: UInt64 = 160

    public private(set) var state: WorkingAudioPolicyState

    public init(state: WorkingAudioPolicyState = WorkingAudioPolicyState()) {
        self.state = state
    }

    public static func clampedGain(_ requestedGain: Double) -> Double {
        if requestedGain.isNaN || requestedGain == -.infinity {
            return 0
        }
        if requestedGain == .infinity {
            return maximumGain
        }
        return min(max(requestedGain, 0), maximumGain)
    }

    @discardableResult
    public mutating func reduce(
        _ event: WorkingAudioPolicyEvent
    ) -> [WorkingAudioPolicyEffect] {
        switch event {
        case let .configure(enabled, requestedGain):
            return configure(enabled: enabled, requestedGain: requestedGain)

        case let .turnStarted(id):
            return startTurn(id: id)

        case let .delayedStartElapsed(turnID, generation):
            guard state.isEnabled,
                  state.activeTurnID == turnID,
                  state.generation == generation,
                  !state.wasLocallyStopped
            else { return [] }
            state.startDelayElapsed = true
            return reconcileTransientBlockers()

        case let .speakingChanged(isSpeaking):
            state.isSpeaking = isSpeaking
            return reconcileTransientBlockers()

        case let .listeningChanged(isListening):
            state.isListening = isListening
            return reconcileTransientBlockers()

        case let .humanSpeechChanged(hasHumanSpeech):
            state.hasHumanSpeech = hasHumanSpeech
            return reconcileTransientBlockers()

        case let .approvalChanged(isAwaitingApproval):
            state.isAwaitingApproval = isAwaitingApproval
            return reconcileTransientBlockers()

        case let .voiceProcessingChanged(isReady):
            state.isVoiceProcessingReady = isReady
            return reconcileTransientBlockers()

        case .localStop:
            guard state.activeTurnID != nil else {
                return hardStop(invalidateGeneration: true)
            }
            state.wasLocallyStopped = true
            return hardStop(invalidateGeneration: true)

        case let .turnCompleted(id):
            guard state.activeTurnID == id else { return [] }
            state.activeTurnID = nil
            state.wasLocallyStopped = false
            return hardStop(invalidateGeneration: true)

        case .disconnected:
            state.isConnected = false
            state.activeTurnID = nil
            state.wasLocallyStopped = false
            return hardStop(invalidateGeneration: true)

        case .routeInvalidated:
            state.isRouteAvailable = false
            state.isVoiceProcessingReady = false
            return hardStop(invalidateGeneration: true)

        case .routeRecovered:
            guard !state.isRouteAvailable else { return [] }
            state.isRouteAvailable = true
            guard state.isEnabled,
                  state.isConnected,
                  let turnID = state.activeTurnID,
                  !state.wasLocallyStopped
            else { return [] }
            return scheduleFreshStart(for: turnID)
        }
    }

    private mutating func configure(
        enabled: Bool,
        requestedGain: Double
    ) -> [WorkingAudioPolicyEffect] {
        let gain = Self.clampedGain(requestedGain)
        let wasEnabled = state.isEnabled
        let oldGain = state.configuredGain
        state.isEnabled = enabled
        state.configuredGain = gain

        guard enabled else {
            return hardStop(invalidateGeneration: wasEnabled)
        }

        if !wasEnabled,
           state.isConnected,
           state.isRouteAvailable,
           let turnID = state.activeTurnID,
           !state.wasLocallyStopped {
            return scheduleFreshStart(for: turnID)
        }

        guard oldGain != gain else { return [] }
        if case .playing = state.playbackState {
            state.playbackState = .playing(gain: gain)
            return [.fadeTo(
                gain: gain,
                durationMilliseconds: Self.restoreMilliseconds
            )]
        }
        return []
    }

    private mutating func startTurn(
        id: String
    ) -> [WorkingAudioPolicyEffect] {
        guard state.activeTurnID != id else { return [] }

        var effects = hardStop(invalidateGeneration: true)
        state.activeTurnID = id
        state.isConnected = true
        state.wasLocallyStopped = false

        if state.isEnabled && state.isRouteAvailable {
            effects.append(contentsOf: scheduleFreshStart(for: id))
        }
        return effects
    }

    private mutating func scheduleFreshStart(
        for turnID: String
    ) -> [WorkingAudioPolicyEffect] {
        state.generation &+= 1
        state.startDelayElapsed = false
        return [.scheduleDelayedStart(
            turnID: turnID,
            generation: state.generation,
            delayMilliseconds: Self.startDelayMilliseconds
        )]
    }

    private mutating func reconcileTransientBlockers(
    ) -> [WorkingAudioPolicyEffect] {
        let mayPlay = state.isEnabled
            && state.isConnected
            && state.isRouteAvailable
            && state.activeTurnID != nil
            && state.startDelayElapsed
            && !state.wasLocallyStopped
            && !state.isSpeaking
            && !state.hasHumanSpeech
            && !state.isAwaitingApproval
            && (!state.isListening || state.isVoiceProcessingReady)

        if mayPlay {
            switch state.playbackState {
            case .stopped:
                state.playbackState = .playing(gain: state.configuredGain)
                return [.startLoop(
                    gain: state.configuredGain,
                    fadeMilliseconds: Self.fadeInMilliseconds
                )]

            case .ducked:
                state.playbackState = .playing(gain: state.configuredGain)
                return [.fadeTo(
                    gain: state.configuredGain,
                    durationMilliseconds: Self.restoreMilliseconds
                )]

            case .playing:
                return []
            }
        }

        if case .playing = state.playbackState {
            state.playbackState = .ducked
            return [.fadeTo(gain: 0, durationMilliseconds: Self.duckMilliseconds)]
        }
        return []
    }

    private mutating func hardStop(
        invalidateGeneration: Bool
    ) -> [WorkingAudioPolicyEffect] {
        if invalidateGeneration {
            state.generation &+= 1
        }
        state.startDelayElapsed = false
        let hadScheduledAudio = state.playbackState != .stopped
        state.playbackState = .stopped
        return hadScheduledAudio ? [.stopAndUnschedule] : []
    }
}
